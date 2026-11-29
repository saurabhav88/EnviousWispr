#if DEBUG
import Foundation
import Testing
import os

@testable import EnviousWisprAudio

/// #4601 §3.1: the audio-unit lane. When these fail, the user sees a frozen app at record start
/// or microphone release, a stuck-microphone notice on a healthy Mac, or a microphone left open
/// after a start that gave up. Deadlines and clock are the test's own; no hardware.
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

  /// A one-shot signal with a fallback so a broken subject fails the test instead of hanging it.
  final class Signal: Sendable {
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
  }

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
        operationRecovered: { id, name, _, _, _, _ in log.add("recovered:\(name)#\(id)") },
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
      "microphone_start", attempt: .init(id: 1), deadline: Self.base + .seconds(5), { 7 },
      disposeLate: { _ in log.add("disposed") })

    guard case .value(let value) = outcome else {
      Issue.record("expected a value, got \(outcome)")
      return
    }
    #expect(value == 7)
    #expect(log.count("disposed") == 0)
    #expect(lane.isWedged == false)
  }

  @Test("ordinary contention waits its turn instead of being refused")
  func contentionWaits() async {
    let timers = ManualTimers()
    let log = Log()
    let lane = makeLane(timers, log)
    let gate = Gate()
    defer { gate.open() }
    guard let first = await startBlockingRead(lane, "probe", gate: gate, log: log) else { return }

    let second = Task { await lane.run("route", deadline: Self.base + .milliseconds(500)) { 2 } }
    #expect(await timers.scheduled(.milliseconds(500)), "the second caller is waiting")
    #expect(lane.isWedged == false)
    gate.open()

    guard case .value = await first.value, case .value(let two) = await second.value else {
      Issue.record("both healthy jobs must return values")
      return
    }
    #expect(await log.waitFor("completed:probe"))
    #expect(await log.waitFor("completed:route"))
    #expect(two == 2)
    #expect(
      log.all.filter { $0.hasPrefix("completed:") } == ["completed:probe", "completed:route"])
  }

  /// Live UAT finding (#4601 arm 5): when this fails, a press right after a take, while a slow
  /// but healthy Bluetooth release is still running, shows "can't reach your microphone" after
  /// one second, because the waiting read's own limit started counting in the queue.
  @Test("a read waiting behind a slow healthy release is bounded by its deadline, not its limit")
  func queuedReadLimitStartsWhenItRuns() async {
    let timers = ManualTimers()
    let log = Log()
    let lane = makeLane(timers, log)
    let gate = Gate()
    defer { gate.open() }
    let releasing = Signal()
    lane.retire {
      log.add("ran:release")
      releasing.fire()
      gate.block()
    }
    #expect(await releasing.wait())

    let read = Task { await lane.run("route", deadline: Self.base + .seconds(4)) { 2 } }
    #expect(await timers.scheduled(.seconds(4)), "the read waits within its own deadline")
    // One read limit passes while it still waits its turn: it must keep waiting.
    timers.fire(AudioUnitLane.readLimit)
    gate.open()

    guard case .value(let two) = await read.value else {
      Issue.record("a read that waited its turn must still answer")
      return
    }
    #expect(two == 2)
    #expect(lane.isWedged == false)
  }

  /// When this fails, a caller waiting behind a stuck driver call waits for as long as the driver
  /// stays stuck (with no deadline of its own: forever) instead of hearing the lane is wedged.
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
      await lane.run("route", deadline: Self.base + .seconds(30)) { () -> Int in
        log.add("ran:route")
        return 2
      }
    }
    #expect(await timers.scheduled(.seconds(30)), "the second read is queued")
    lane.retire { log.add("ran:retire") }
    timers.fire(AudioUnitLane.readLimit)
    #expect(lane.isWedged)

    guard case .wedged = await queued.value else {
      Issue.record("a queued read must hear the wedge at once")
      return
    }
    gate.open()
    _ = await stuck.value
    await lane.drainForTesting()
    #expect(log.count("ran:route") == 0, "the answered read runs no native work")
    #expect(log.count("ran:retire") == 1, "a queued release still runs")
  }

  @Test(
    "a queued job whose caller left runs no native work and wedges nothing",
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
        { () -> Int in
          log.add("ran:open")
          return 3
        }, disposeLate: { _ in log.add("disposed") })
    }
    #expect(await timers.scheduled(.seconds(2)))
    if how == "deadline" { timers.fire(.seconds(2)) } else { queued.cancel() }
    let outcome = await queued.value
    switch (how, outcome) {
    case ("deadline", .timedOut), ("cancel", .abandoned): break
    default: Issue.record("unexpected outcome \(outcome) for \(how)")
    }
    gate.open()
    _ = await first.value
    await lane.drainForTesting()

    #expect(log.count("ran:open") == 0)
    #expect(log.count("disposed") == 0)
    #expect(log.count("timedOut:") == 0)
    #expect(log.count("recovered:") == 0)
    #expect(lane.isWedged == false)
  }

  @Test("a job past its own limit wedges the lane: new starts are refused, release still queues")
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
      { () -> Int in
        log.add("ran:open")
        return 1
      }, disposeLate: { _ in })
    guard case .wedged = refused else {
      Issue.record("expected an immediate refusal, got \(refused)")
      return
    }
    lane.retire { log.add("ran:retire") }
    let available = Signal()
    lane.whenAvailable { available.fire() }

    gate.open()
    _ = await stuck.value
    #expect(await available.wait(), "availability follows the queued release")
    #expect(log.count("ran:open") == 0)
    #expect(log.count("recovered:probe") == 1)
    #expect(log.count("timedOut:probe") == 1, "one timeout per stalled job")
    let order = log.all.filter { $0.hasPrefix("recovered:probe") || $0 == "ran:retire" }
      .map { $0.hasPrefix("recovered:probe") ? "recovered:probe" : $0 }
    #expect(order == ["recovered:probe", "ran:retire"])
    #expect(lane.isWedged == false)
  }

  @Test(
    "an open whose caller left is disposed by the lane before later jobs and before availability",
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
        { () -> Int in
          entered.fire()
          gate.block()
          return 11
        }, disposeLate: { value in log.add("disposed:\(value)") })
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
    #expect(log.all.filter { !$0.hasPrefix("completed:") } == ["disposed:11", "ran:retire"])
    #expect(log.count("recovered:") == 0, "no stall happened: the open never passed its limit")
  }

  @Test("a release queued before an open finishes first")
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
        { () -> Int in
          log.add("ran:open")
          return 1
        }, disposeLate: { _ in })
    }
    #expect(await timers.scheduled(.seconds(5)))
    gate.open()
    guard case .value = await open.value else {
      Issue.record("a healthy release must not refuse the open")
      return
    }
    #expect(log.all.filter { $0.hasPrefix("ran:") } == ["ran:retire", "ran:open"])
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
        { () -> Int in
          log.add("ran:open")
          return 1
        }, disposeLate: { _ in log.add("disposed") })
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
    await lane.drainForTesting()
    #expect(log.count("ran:open") == 0)
    #expect(log.count("disposed") == 0)
    #expect(log.count("timedOut:") == 0)
    #expect(log.count("recovered:") == 0)
    #expect(lane.isWedged == false)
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
        { () -> Int in
          entered.fire()
          gate.block()
          return 21
        }, disposeLate: { value in log.add("disposed:\(value)") })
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

  @Test("two concurrent opens for one attempt: exactly one is admitted")
  func duplicateAttemptIsAtomic() async {
    for round in 0..<20 {
      let timers = ManualTimers()
      let log = Log()
      // An admitted open schedules its 5 s caller timer; a refused one returns at once.
      // Either way it arrives exactly once, so the gate opens only after both decided.
      let arrivals = Arrivals(target: 2)
      let lane = AudioUnitLane(
        label: "test.audio.unit-lane.duplicate",
        schedule: { delay, fire in
          timers.schedule(delay, fire)
          if delay == .seconds(5) { arrivals.add() }
        },
        now: { Self.base })
      let gate = Gate()
      guard let first = await startBlockingRead(lane, "probe", gate: gate, log: log) else { return }
      let attempt = UInt64(100 + round)
      let opens = (0..<2).map { index in
        Task { () -> AudioUnitLane.Outcome<Int> in
          let outcome = await lane.open(
            "microphone_start", attempt: .init(id: attempt), deadline: Self.base + .seconds(5),
            { index }, disposeLate: { _ in })
          if case .abandoned = outcome { arrivals.add() }
          return outcome
        }
      }
      #expect(await arrivals.reached.wait(), "round \(round): both opens decided")
      gate.open()
      var outcomes: [AudioUnitLane.Outcome<Int>] = []
      for open in opens { outcomes.append(await open.value) }
      _ = await first.value
      let values = outcomes.filter { if case .value = $0 { return true } else { return false } }
      let abandoned = outcomes.filter { if case .abandoned = $0 { return true } else { return false } }
      #expect(values.count == 1 && abandoned.count == 1, "round \(round): \(outcomes)")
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
    await lane.drainForTesting()
    #expect(stalls.all.isEmpty, "a read and a release leave the arm in place")

    _ = await lane.open(
      "microphone_start", attempt: .init(id: 6), deadline: Self.base + .seconds(5), { 1 },
      disposeLate: { _ in })
    #expect(stalls.all == ["stalled"])
    #expect(log.count("stall:microphone_start") == 1)
  }

  /// #4601 §3.9: a named-read arm waits for that read; other reads, the open and a release
  /// leave it in place, and it fires once.
  @Test("a stall armed for one named read is consumed once, only by that read")
  func stallArmSelectsItsNamedRead() async {
    let timers = ManualTimers()
    let log = Log()
    let stalls = Log()
    let lane = makeLane(timers, log, stalls: stalls)
    lane.armStall(for: .read("running_probe"), .seconds(3))

    _ = await lane.run("route_resolve") { 1 }
    lane.retire {}
    _ = await lane.open(
      "microphone_start", attempt: .init(id: 7), deadline: Self.base + .seconds(5), { 1 },
      disposeLate: { _ in })
    await lane.drainForTesting()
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
/// release hung, or how many starts were refused meanwhile. Native calls are injected.
@Suite("Stuck release telemetry — #4934", .tags(.observabilityContract))
struct StuckReleaseStepTests {
  @Test("a release stuck in stop is sampled as stop, and counts only winning wedge refusals")
  func stuckStepAndRefusals() async {
    let timers = AudioUnitLaneTests.ManualTimers()
    let log = AudioUnitLaneTests.Log()
    let lane = AudioUnitLane(
      label: "test.audio.unit-lane.step",
      schedule: { delay, fire in timers.schedule(delay, fire) },
      now: { AudioUnitLaneTests.base },
      hooks: .init(
        operationTimedOut: { _, _, _, step in log.add("timedOut:\(step.map { "\($0)" } ?? "nil")") },
        operationRecovered: { _, _, _, _, step, refused in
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
        seen("removeListener")
        return noErr
      },
      storageReleased: {})
    let resources = HALUnitResources.makeForTesting(
      stage: .started, native: native, listenerCount: 1)
    lane.retire(progress: progress) { resources.retire(progress: progress) }
    #expect(await log.waitFor("stop@stop"), "the release is blocked in stop")

    let queued = Task {
      await lane.run("route", deadline: AudioUnitLaneTests.base + .seconds(21)) { 1 }
    }
    let withdrawn = Task {
      await lane.run("probe", deadline: AudioUnitLaneTests.base + .seconds(22)) { 1 }
    }
    #expect(await timers.scheduled(.seconds(21)))
    #expect(await timers.scheduled(.seconds(22)))
    withdrawn.cancel()
    guard case .abandoned = await withdrawn.value else {
      Issue.record("the withdrawn read must be abandoned")
      return
    }
    #expect(await timers.scheduled(AudioUnitLane.retireLimit))
    timers.fire(AudioUnitLane.retireLimit)
    guard case .wedged = await queued.value else {
      Issue.record("the queued read must hear the wedge")
      return
    }
    guard case .wedged = await lane.run("late", { 1 }) else {
      Issue.record("a new read must be refused")
      return
    }
    gate.open()
    #expect(await log.waitFor("recovered:stop:2"), "got \(log.all)")
    #expect(log.all.contains("timedOut:stop"))
    #expect(log.all.contains("removeListener@listenerRemoval"))
    #expect(log.all.contains("uninitialize@uninitialize"))
    #expect(log.all.contains("dispose@dispose"))
    #expect(progress.current == .cleanup)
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
        operationRecovered: { _, _, _, _, sampled, refused in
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
