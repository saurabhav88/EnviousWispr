import EnviousWisprCore
import Foundation
import os

/// Off-main serial IPC lane for HIServices pasteboard reads (`#2705` Finding 6, `#4899`).
///
/// Mirrors `CoreAudioQueryLane`: at most one OS pasteboard materialization runs on `queue` at a
/// time, bounded by a single monotonic `deadline`. If a foreign pasteboard owner (`PasteboardCopyItemFlavorData`)
/// hangs, the main-actor caller resumes at `bound` with `.timedOut` while `busy` stays armed until
/// the wedged worker actually exits, so repeated calls return `.busy` immediately instead of piling
/// up blocked threads.
package final class ClipboardReadLane: Sendable {
  package enum Outcome<Value: Sendable>: Sendable {
    case value(Value)
    case timedOut
    case busy
  }

  /// Schedules a deadline callback on an external timer; returns a cancel handle.
  package typealias DeadlineScheduler =
    @Sendable (_ bound: Duration, _ fire: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)?

  private let queue: DispatchQueue
  private let busy = OSAllocatedUnfairLock(initialState: false)
  private let scheduleDeadline: DeadlineScheduler
  private let now: @Sendable () -> ContinuousClock.Instant

  package init(
    label: String = "com.enviouswispr.clipboard.read",
    scheduleDeadline: @escaping DeadlineScheduler = ClipboardReadLane.defaultScheduleDeadline,
    now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
  ) {
    self.queue = DispatchQueue(label: label, qos: .userInitiated)
    self.scheduleDeadline = scheduleDeadline
    self.now = now
  }

  package static let defaultScheduleDeadline: DeadlineScheduler = { bound, fire in
    final class WorkBox: @unchecked Sendable {
      let item: DispatchWorkItem
      init(_ item: DispatchWorkItem) { self.item = item }
    }
    let box = WorkBox(DispatchWorkItem(block: fire))
    let nanoseconds = max(
      0, bound.components.seconds * 1_000_000_000 + bound.components.attoseconds / 1_000_000_000)
    DispatchQueue.global(qos: .userInitiated).asyncAfter(
      deadline: .now() + .nanoseconds(Int(clamping: nanoseconds)),
      execute: box.item)
    return { box.item.cancel() }
  }

  package func bounded<Value: Sendable>(
    bound: Duration,
    read: @escaping @Sendable (
      _ deadline: ContinuousClock.Instant,
      _ now: @escaping @Sendable () -> ContinuousClock.Instant
    ) -> Value
  ) async -> Outcome<Value> {
    let admitted = busy.withLock { isBusy -> Bool in
      guard !isBusy else { return false }
      isBusy = true
      return true
    }
    guard admitted else { return .busy }

    let start = now()
    let deadline = start + bound
    guard bound > .zero, start < deadline else {
      busy.withLock { $0 = false }
      return .timedOut
    }

    let resumed = OSAllocatedUnfairLock(initialState: false)
    let cancelLock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    let claimResume: @Sendable () -> Bool = {
      resumed.withLock { alreadyResumed in
        guard !alreadyResumed else { return false }
        alreadyResumed = true
        return true
      }
    }

    return await withCheckedContinuation { continuation in
      let cancelHandle = scheduleDeadline(bound) {
        if claimResume() {
          continuation.resume(returning: .timedOut)
        }
      }
      cancelLock.withLock { $0 = cancelHandle }

      let clock = self.now
      queue.async { [weak self] in
        guard let self else {
          if claimResume() { continuation.resume(returning: .timedOut) }
          return
        }
        let value: Value? = clock() < deadline ? read(deadline, clock) : nil
        let finished = clock()
        let pastDeadline = value == nil || finished >= deadline

        // Release admission strictly AFTER the HIServices read has returned.
        self.busy.withLock { $0 = false }
        cancelLock.withLock { handle in
          let fn = handle
          handle = nil
          return fn
        }?()

        if claimResume() {
          if let value, !pastDeadline {
            continuation.resume(returning: .value(value))
          } else {
            continuation.resume(returning: .timedOut)
          }
        } else {
          let elapsedMs = Int((finished - start) / .milliseconds(1))
          let boundMs = Int(bound / .milliseconds(1))
          Task {
            await AppLogger.shared.log(
              "ClipboardReadLane: abandoned pasteboard read unblocked after \(elapsedMs)ms (bound=\(boundMs)ms)",
              level: .info, category: "PipelineTiming")
          }
        }
      }
    }
  }
}
