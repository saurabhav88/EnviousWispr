import Foundation
import os

/// Counts every MLX entry in flight and refuses new ones once quit has begun (#3939). Process
/// wide because MLX's scheduler is: its static destructor commits the GPU command buffer, so
/// `exit()` must not run while any entry is still encoding into it. Admission and the flag share
/// one lock, so no entry can pass the check after `drainForTermination` has set it.
package final class QuitDrainGate: @unchecked Sendable {
  /// Scoped admission ticket holding one active entry until `finish()` (or `deinit`).
  package final class Ticket: @unchecked Sendable {
    private let gate: QuitDrainGate
    private let completed = OSAllocatedUnfairLock(initialState: false)

    fileprivate init(gate: QuitDrainGate) {
      self.gate = gate
    }

    package func finish() {
      let shouldLeave = completed.withLock { done -> Bool in
        guard !done else { return false }
        done = true
        return true
      }
      if shouldLeave { gate.leave() }
    }

    deinit {
      finish()
    }
  }

  package init() {}

  private let condition = NSCondition()
  private var active = 0
  private var terminating = false
  private var sealed = false

  /// `duringQuit`: during quit, cleanup may enter only while an existing reservation
  /// (`active > 0`) keeps the drain open, and never after a successful drain seals admission.
  func enter(duringQuit: Bool = false) -> Bool {
    condition.lock()
    defer { condition.unlock() }
    if sealed { return false }
    if terminating {
      guard duringQuit, active > 0 else { return false }
    }
    active += 1
    return true
  }

  /// Acquires a scoped reservation ticket, returning `nil` if admission is already closed/sealed.
  func enterTicket(duringQuit: Bool = false) -> Ticket? {
    guard enter(duringQuit: duringQuit) else { return nil }
    return Ticket(gate: self)
  }

  func leave() {
    condition.lock()
    if active > 0 {
      active -= 1
      if active == 0 { condition.broadcast() }
    }
    condition.unlock()
  }

  /// Refuses new work, then waits up to `timeout` seconds for entries in flight. A successful
  /// drain (`active == 0`) permanently seals admission so no late MLX call can follow.
  func drain(timeout: TimeInterval) -> Bool {
    condition.lock()
    defer { condition.unlock() }
    terminating = true
    let deadline = Date(timeIntervalSinceNow: timeout)
    while active > 0 {
      if !condition.wait(until: deadline) { break }
    }
    if active == 0 {
      sealed = true
      return true
    }
    return false
  }
}
