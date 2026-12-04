import Foundation
import os

/// Single off-main authority for synchronously dropping heavy ML models, tokenizers,
/// Core ML objects, MLX weights, and VAD handles on a dedicated serial `.utility` queue
/// so `@MainActor` releases and owner `deinit`s never block the main thread (#4927, #5165).
///
/// Only synchronous cleanup/deallocation belongs on this queue; async lifecycle ordering
/// (`unload()`, `close()`, `drainForTermination()`) stays with the owning domain actors.
public enum OffMainModelTeardown {
  private static let queue = DispatchQueue(
    label: "com.enviouswispr.off-main-model-teardown",
    qos: .utility
  )

  /// One-shot single-owner box kept private so non-`Sendable` payloads remain
  /// actor-confined until final synchronous transfer and worker clearance.
  private final class TransferSlot<Value>: @unchecked Sendable {
    private var value: Value?

    init(taking slot: inout Value?) {
      self.value = nil
      swap(&self.value, &slot)
    }

    func clear() {
      value = nil
    }
  }

  fileprivate final class PendingRelease: @unchecked Sendable {
    private struct State {
      var completed = false
      var waiters: [CheckedContinuation<Void, Never>] = []
    }

    static let alreadyCompleted: PendingRelease = {
      let release = PendingRelease()
      release.finish()
      return release
    }()

    private let state = OSAllocatedUnfairLock(initialState: State())

    func finish() {
      let waiters = state.withLock { current -> [CheckedContinuation<Void, Never>] in
        guard !current.completed else { return [] }
        current.completed = true
        let pending = current.waiters
        current.waiters.removeAll(keepingCapacity: false)
        return pending
      }
      for waiter in waiters {
        waiter.resume()
      }
    }

    func wait() async {
      await withCheckedContinuation { continuation in
        let done = state.withLock { current -> Bool in
          if current.completed { return true }
          current.waiters.append(continuation)
          return false
        }
        if done {
          continuation.resume()
        }
      }
    }
  }

  /// Completion handle confirming that the transferred hold was cleared on the worker queue.
  public struct ReleaseHandle: Sendable {
    private let pending: PendingRelease

    fileprivate init(pending: PendingRelease) {
      self.pending = pending
    }

    public static let completed = ReleaseHandle(pending: .alreadyCompleted)

    public func wait() async {
      await pending.wait()
    }
  }

  /// Synchronously clears `slot` before publishing a one-shot handoff onto the background
  /// teardown queue. The worker explicitly drops the transferred value before `wait()` resolves.
  @discardableResult
  public static func release<T>(
    _ slot: inout T?,
    duringDrop: (@Sendable (_ drop: () -> Void) -> Void)? = nil
  ) -> ReleaseHandle {
    guard slot != nil else { return .completed }
    let transfer = TransferSlot(taking: &slot)
    let pending = PendingRelease()
    queue.async {
      if let duringDrop {
        duringDrop { transfer.clear() }
        transfer.clear()
      } else {
        transfer.clear()
      }
      pending.finish()
    }
    return ReleaseHandle(pending: pending)
  }

  /// Enqueues a synchronous cleanup closure on the off-main teardown queue.
  @discardableResult
  public static func enqueue(_ work: @escaping @Sendable () -> Void) -> ReleaseHandle {
    let pending = PendingRelease()
    queue.async {
      work()
      pending.finish()
    }
    return ReleaseHandle(pending: pending)
  }

  /// Waits until all previously queued off-main releases have finished.
  public static func flushForTesting() async {
    await enqueue {}.wait()
  }
}
