import Dispatch
import Foundation
import os

/// One opportunity to start optional work for a specific request. Withdrawal can still
/// stop subsequent work after the irreversible action won. This is the last lock in order:
/// callers may already hold a gesture or progress lock, so never invoke a listener inline.
package final class RevocableStartPermission: Sendable {
  private struct State: Sendable {
    var claimed = false
    var revoked = false
    var wakeups: [@Sendable () -> Void] = []
  }

  private let state = OSAllocatedUnfairLock(initialState: State())

  /// In-memory identity shared by the provisional and accepted speaker intents.
  package let speakerID = UUID()

  package init() {}

  package var isRevoked: Bool { state.withLock { $0.revoked } }

  package func claim(before cutoff: ContinuousClock.Instant) -> Bool {
    state.withLock { s in
      guard !s.revoked, !s.claimed, ContinuousClock.now < cutoff else { return false }
      s.claimed = true
      return true
    }
  }

  package func revoke() {
    let wakeups = state.withLock { s in
      s.revoked = true
      defer { s.wakeups.removeAll() }
      return s.wakeups
    }
    for wake in wakeups { DispatchQueue.global(qos: .userInitiated).async(execute: wake) }
  }

  /// Capture the waiter weakly if it retains this permission.
  package func whenRevoked(_ body: @escaping @Sendable () -> Void) {
    let alreadyRevoked = state.withLock { s in
      guard !s.revoked else { return true }
      s.wakeups.append(body)
      return false
    }
    if alreadyRevoked { DispatchQueue.global(qos: .userInitiated).async(execute: body) }
  }
}
