import Foundation
import Testing
import os

@testable import EnviousWisprCore
@testable import EnviousWisprLLM

/// #5027: verifies cancellable deadlines and Apple Diagnostics gates never wait past their
/// budget or past cancellation for a child that ignores `Task.cancel()` or blocks in `onCancel`.
@Suite("Apple Intelligence diagnostics deadlines (#5027)", .tags(.productOutcome))
struct AppleIntelligenceDiagnosticsDeadlineTests {

  @Test("diagnostics gate times out at deadline, rejects overlapping contention, and coalesces recovery")
  func stubbornProbeTimesOutAndCoalescesOnSlot() async {
    let slot = AppleIntelligenceDiagnosticsService.PhysicalGateSlot()
    let entered = AsyncStream<Void>.makeStream()
    let exited = AsyncStream<Void>.makeStream()
    let deadline = AsyncStream<Void>.makeStream()
    let slotDeadline = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    let releaseCancel = AsyncStream<Void>.makeStream()
    defer {
      deadline.continuation.finish()
      slotDeadline.continuation.finish()
      release.continuation.finish()
      releaseCancel.continuation.finish()
    }
    let task = Task {
      await AppleIntelligenceDiagnosticsService.gateWithinDeadline(
        seconds: 60, timeoutSummary: "Probe timed out after 3s", physicalSlot: slot,
        waitForDeadline: { for await _ in deadline.stream {} },
        onPhysicalExit: { exited.continuation.finish() }
      ) {
        await withTaskCancellationHandler {
          entered.continuation.finish()
          let stream = release.stream
          await Task { for await _ in stream {} }.value
          return .passed(summary: "late")
        } onCancel: {
          // Block synchronously in `onCancel` until test cleanup: caller must not wait for this.
          let sem = DispatchSemaphore(value: 0)
          Task.detached {
            for await _ in releaseCancel.stream {}
            sem.signal()
          }
          _ = sem.wait(timeout: .now() + .seconds(2))
        }
      }
    }
    let result = await withDeadline(seconds: 2) {
      for await _ in entered.stream {}
      deadline.continuation.finish()
      return await task.value
    }
    if result == nil { Issue.record("diagnostics gate stalled past deadline or blocking onCancel") }
    #expect(result?.status == .timedOut)
    #expect(result?.summary == "Probe timed out after 3s")

    // If a retry's slot budget expires while probe 1 still runs, it returns .timedOut cleanly.
    let retryEntered = OSAllocatedUnfairLock(initialState: false)
    slotDeadline.continuation.finish()
    let retryTimeout = await AppleIntelligenceDiagnosticsService.gateWithinDeadline(
      seconds: 60, timeoutSummary: "Probe timed out after 3s", physicalSlot: slot,
      waitForSlot: { for await _ in slotDeadline.stream {} }
    ) {
      retryEntered.withLock { $0 = true }
      return .passed(summary: "should not run")
    }
    #expect(retryTimeout.status == .timedOut)
    #expect(retryEntered.withLock { $0 } == false)

    // A retry with remaining slot budget waits and succeeds automatically when probe 1 exits.
    let queuedRetry = Task {
      await AppleIntelligenceDiagnosticsService.gateWithinDeadline(
        seconds: 60, timeoutSummary: "Probe timed out after 3s", physicalSlot: slot
      ) { .passed(summary: "ok") }
    }
    releaseCancel.continuation.finish()
    release.continuation.finish()
    _ = await task.value
    let slotReleased = await withDeadline(seconds: 2) {
      for await _ in exited.stream {}
      return true
    }
    #expect(slotReleased == true)
    let recovered = await withDeadline(seconds: 2) { await queuedRetry.value }
    #expect(recovered?.status == .passed)
  }

  @Test("cancellable deadline wakes immediately on cancel without running stale post-winner work")
  func cancellableDeadlineWakesOnCancel() async {
    let entered = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    defer { release.continuation.finish() }
    let task = Task {
      await withCancellableDeadlineImpl(seconds: 60) {
        entered.continuation.finish()
        let stream = release.stream
        await Task { for await _ in stream {} }.value
        return true
      }
    }
    let outcome = await withDeadline(seconds: 2) {
      for await _ in entered.stream {}
      task.cancel()
      return await task.value
    }
    if outcome == nil { Issue.record("cancelled deadline waited on 60s timer") }
    release.continuation.finish()
    _ = await task.value
    guard case .cancelled = outcome else {
      Issue.record("expected .cancelled, got \(String(describing: outcome))")
      return
    }

    // Cancelled gate never derives .available even if report derivation checks all gates.
    let timedOutGate = AIGateResult.timedOut(summary: "Probe cancelled")
    let passGate = AIGateResult.passed(summary: "ok")
    let status = AppleIntelligenceAvailabilityReport.deriveOverallStatus(
      from: AIGateSet(
        build: passGate, runtime: passGate, eligibility: passGate, modelAccess: passGate,
        functionalProbe: timedOutGate))
    #expect(status == .degraded)

    // Pre-cancelled worker skips invoking `operation` completely.
    let ran = OSAllocatedUnfairLock(initialState: false)
    let cancelledTask = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return await withCancellableDeadlineImpl(seconds: 60) {
        ran.withLock { $0 = true }
        return true
      }
    }
    let skippedOutcome = await cancelledTask.value
    guard case .cancelled = skippedOutcome else {
      Issue.record("expected pre-cancelled outcome, got \(skippedOutcome)")
      return
    }
    #expect(ran.withLock { $0 } == false)
  }

  @Test("exhausted overall diagnostics budget or past monotonic deadline skips starting operation")
  func exhaustedOverallBudgetSkipsDiagnosticsOperation() async {
    let slot = AppleIntelligenceDiagnosticsService.PhysicalGateSlot()
    let ran = OSAllocatedUnfairLock(initialState: false)
    let zeroResult = await AppleIntelligenceDiagnosticsService.gateWithinDeadline(
      seconds: 3, slotBudgetSeconds: 0, timeoutSummary: "Probe timed out after 3s",
      physicalSlot: slot
    ) {
      ran.withLock { $0 = true }
      return .passed(summary: "should not run")
    }
    #expect(zeroResult.status == .timedOut)
    #expect(ran.withLock { $0 } == false)

    let expiredResult = await AppleIntelligenceDiagnosticsService.gateWithinDeadline(
      seconds: 3, overallDeadline: ContinuousClock.now - .milliseconds(1),
      timeoutSummary: "Probe timed out after 3s", physicalSlot: slot
    ) {
      ran.withLock { $0 = true }
      return .passed(summary: "should not run")
    }
    #expect(expiredResult.status == .timedOut)
    #expect(ran.withLock { $0 } == false)

    let waitRan = OSAllocatedUnfairLock(initialState: false)
    let staleOutcome = await withCancellableDeadlineImpl(
      seconds: 60, deadline: ContinuousClock.now - .milliseconds(1)
    ) {
      waitRan.withLock { $0 = true }
      return true
    }
    guard case .timedOut = staleOutcome else {
      Issue.record("expected expired monotonic deadline to return .timedOut, got \(staleOutcome)")
      return
    }
    #expect(waitRan.withLock { $0 } == false)
  }
}
