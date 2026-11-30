import Foundation
import Testing
import os

@testable import EnviousWisprServices

/// #4930: the PostHog lane runs app captures off the main thread, in call order, stamped with the
/// caller's time. The lane is the only place the SDK's synchronous disk write happens.
@Suite(.tags(.observabilityContract))
struct PostHogLaneTests {
  private struct Call: Equatable {
    let event: String
    let onMain: Bool
    let timestamp: Date
  }

  private final class Recorder: Sendable {
    private let calls = OSAllocatedUnfairLock(initialState: [Call]())
    var all: [Call] { calls.withLock { $0 } }

    func sdk() -> PostHogLane.SDK {
      PostHogLane.SDK(
        capture: { event, _, timestamp in
          let call = Call(event: event, onMain: Thread.isMainThread, timestamp: timestamp)
          self.calls.withLock { $0.append(call) }
        },
        flush: {})
    }
  }

  /// Fails the test, rather than hanging it, when work queued before this call does not finish.
  private func expectDrained(_ lane: PostHogLane) {
    let done = DispatchSemaphore(value: 0)
    lane.async { done.signal() }
    #expect(done.wait(timeout: .now() + 5) == .success, "lane work queued earlier never finished")
  }

  @Test("captures from the main actor run off main, in call order")
  @MainActor func capturesRunOffMainInOrder() {
    let recorder = Recorder()
    let lane = PostHogLane(label: "test.posthog-lane", sdk: recorder.sdk(), clock: { Date() })

    lane.capture("first", properties: ["k": 1])
    lane.capture("second")
    expectDrained(lane)

    #expect(recorder.all.map(\.event) == ["first", "second"])
    #expect(recorder.all.allSatisfy { !$0.onMain })
  }

  @Test("the SDK receives the caller's time, not the time the lane ran")
  @MainActor func timestampIsTakenAtTheCall() {
    let recorder = Recorder()
    let now = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_000))
    let lane = PostHogLane(
      label: "test.posthog-lane", sdk: recorder.sdk(), clock: { now.withLock { $0 } })
    let gate = DispatchSemaphore(value: 0)
    let gateHeld = OSAllocatedUnfairLock(initialState: false)
    lane.async {  // hold the lane so the capture runs after the clock moves
      let released = gate.wait(timeout: .now() + 5) == .success
      gateHeld.withLock { $0 = released }
    }

    lane.capture("held")
    now.withLock { $0 = Date(timeIntervalSince1970: 2_000) }
    gate.signal()
    expectDrained(lane)

    #expect(gateHeld.withLock { $0 }, "the gate timed out, so the lane did not run after the clock moved")
    #expect(recorder.all.map(\.timestamp) == [Date(timeIntervalSince1970: 1_000)])
  }
}
