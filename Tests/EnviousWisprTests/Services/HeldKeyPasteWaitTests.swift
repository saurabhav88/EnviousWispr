import Foundation
import Testing

@testable import EnviousWisprServices

/// #5331 Phase B: the automatic paste's wait for held modifier keys.
///
/// Product Outcome: when this fails, a dictation either pastes while a key is still held (turning
/// Cmd+V into another shortcut), never pastes after the key comes up, or keeps waiting after the
/// user pressed Escape, started a new take, switched apps or copied something else.
@MainActor
@Suite(.tags(.productOutcome), .timeLimit(.minutes(1)))
struct HeldKeyPasteWaitTests {

  /// A manual clock whose sleep advances it, so no real time passes.
  @MainActor final class Clock {
    var now = ContinuousClock.now
    var sleeps = 0
    var onSleep: (@MainActor () -> Void)?
    // settle: manual clock seam; advances the fake clock, no real time passes
    func sleep(_ d: Duration) async {
      sleeps += 1
      now = now.advanced(by: d)
      onSleep?()
      await Task.yield()
    }
  }

  private func env(
    _ clock: Clock, held: @escaping @MainActor () -> Bool,
    cancelKey: @escaping @MainActor () -> Bool = { false },
    invalidation: @escaping @MainActor () -> HeldKeyPasteWait.EndReason? = { nil },
    cutoff: Duration? = nil
  ) -> HeldKeyPasteWait.Environment {
    HeldKeyPasteWait.Environment(
      isHeld: held, cancelKeyDown: cancelKey, invalidation: invalidation,
      tick: .milliseconds(15), cutoff: cutoff, now: { clock.now },
      sleep: { await clock.sleep($0) })
  }

  @Test("Keys clear on the first read: no wait, no sleep, no arming")
  func clearReturnsAtOnce() async {
    let wait = HeldKeyPasteWait()
    let clock = Clock()
    var armed: [Bool] = []
    wait.onActiveChanged = { armed.append($0) }
    let outcome = await wait.wait(env(clock, held: { false }))
    #expect(outcome == .notHeld)
    #expect(clock.sleeps == 0)
    #expect(armed.isEmpty)
  }

  @Test(
    "Held, then released after 3 s: one released outcome with the waited time, armed then disarmed")
  func releasedAfterLongHold() async {
    let wait = HeldKeyPasteWait()
    let clock = Clock()
    let start = clock.now
    var armed: [Bool] = []
    wait.onActiveChanged = { armed.append($0) }
    let outcome = await wait.wait(env(clock, held: { clock.now - start < .seconds(3) }))
    guard case .released(let ms) = outcome else {
      Issue.record("expected released, got \(outcome)")
      return
    }
    #expect((3000...3015).contains(ms))
    #expect(armed == [true, false])
    #expect(!wait.isActive)
  }

  @Test("No give-up timer without the UAT cutoff: a 10-minute hold still waits")
  func noDeadline() async {
    let wait = HeldKeyPasteWait()
    let clock = Clock()
    let start = clock.now
    let outcome = await wait.wait(env(clock, held: { clock.now - start < .seconds(600) }))
    guard case .released = outcome else {
      Issue.record("expected released, got \(outcome)")
      return
    }
  }

  @Test("The UAT cutoff ends the wait just after it, never before")
  func cutoffBoundary() async {
    let wait = HeldKeyPasteWait()
    let clock = Clock()
    let outcome = await wait.wait(env(clock, held: { true }, cutoff: .milliseconds(1000)))
    guard case .ended(.cutoff, let ms) = outcome else {
      Issue.record("expected cutoff, got \(outcome)")
      return
    }
    #expect((1000...1015).contains(ms))
    let clock2 = Clock()
    let start2 = clock2.now
    let early = await wait.wait(
      env(clock2, held: { clock2.now - start2 < .milliseconds(990) }, cutoff: .milliseconds(1000)))
    guard case .released = early else {
      Issue.record("expected released, got \(early)")
      return
    }
  }

  @Test("end(_:) from outside ends the active wait with that reason")
  func externalEnd() async {
    for reason in [HeldKeyPasteWait.EndReason.escape, .newPress, .lock, .quit] {
      let wait = HeldKeyPasteWait()
      let clock = Clock()
      clock.onSleep = { if clock.sleeps == 3 { _ = wait.end(reason) } }
      let outcome = await wait.wait(env(clock, held: { true }))
      guard case .ended(let got, _) = outcome else {
        Issue.record("expected ended, got \(outcome)")
        continue
      }
      #expect(got == reason)
      #expect(wait.isActive == false)
    }
  }

  @Test("end(_:) with nothing waiting does nothing and reports false")
  func endWithoutWait() {
    let wait = HeldKeyPasteWait()
    #expect(!wait.end(.escape))
    #expect(wait.end(.newPress) == false)
  }

  @Test("Quit admission already closed: no wait and no paste, even with keys held")
  func quitClosedBeforeWait() async {
    let wait = HeldKeyPasteWait()
    wait.admissionClosed = { true }
    let outcome = await wait.wait(env(Clock(), held: { true }))
    #expect(outcome == .ended(.quit, waitedMs: 0))
  }

  @Test("The cancel key down ends the wait as Escape even while a modifier is held")
  func cancelKeyWhileHeld() async {
    let wait = HeldKeyPasteWait()
    let clock = Clock()
    let start = clock.now
    let outcome = await wait.wait(
      env(clock, held: { true }, cancelKey: { clock.now - start >= .milliseconds(500) }))
    guard case .ended(.escape, _) = outcome else {
      Issue.record("expected escape, got \(outcome)")
      return
    }
  }

  @Test("A destination or clipboard change ends the wait before a release in the same tick")
  func invalidationBeatsRelease() async {
    for reason in [HeldKeyPasteWait.EndReason.focusChanged, .clipboardChanged] {
      let wait = HeldKeyPasteWait()
      let clock = Clock()
      let start = clock.now
      let changed = { clock.now - start >= .milliseconds(300) }
      let outcome = await wait.wait(
        env(clock, held: { !changed() }, invalidation: { changed() ? reason : nil }))
      guard case .ended(let got, _) = outcome else {
        Issue.record("expected ended, got \(outcome)")
        continue
      }
      #expect(got == reason)
    }
  }

  @Test("A cancelled delivering task ends the wait without a release")
  func taskCancellation() async {
    let wait = HeldKeyPasteWait()
    let clock = Clock()
    let task = Task { @MainActor in await wait.wait(env(clock, held: { true })) }
    while !wait.isActive { await Task.yield() }
    task.cancel()
    let outcome = await task.value
    guard case .ended(.cancelled, _) = outcome else {
      Issue.record("expected cancelled, got \(outcome)")
      return
    }
  }

  @Test("Telemetry labels are the closed set")
  func labels() {
    #expect(HeldKeyPasteWait.telemetryLabel(.notHeld) == "none")
    #expect(HeldKeyPasteWait.telemetryLabel(.released(waitedMs: 5)) == "released")
    #expect(HeldKeyPasteWait.telemetryLabel(.ended(.newPress, waitedMs: 5)) == "ended_new_press")
    #expect(HeldKeyPasteWait.telemetryLabel(.ended(.focusChanged, waitedMs: 5)) == "ended_focus")
    #expect(
      HeldKeyPasteWait.telemetryLabel(.ended(.clipboardChanged, waitedMs: 5)) == "ended_clipboard")
  }
}
