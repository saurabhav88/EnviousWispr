import CoreAudio
import Foundation
import os

/// A data-blind device registration. Only the live composition provides a factory.
/// nil means unavailable and clean. A thrown error means shutdown was not verified.
package typealias FastBluetoothOpen =
  @Sendable (
    UInt32, String, @escaping @Sendable () -> Bool
  ) throws -> (valid: @Sendable () -> Bool, stop: @Sendable () -> Bool)?

/// Own the registration from before Start until after Destroy, even when an
/// opt-out, call or quit outruns Start. All native calls run on the format queue.
final class FastBluetoothLink: Sendable {
  typealias Sample = BluetoothHeadsetSnapshot.Reading
  typealias Handle = (valid: @Sendable () -> Bool, stop: @Sendable () -> Bool)
  enum Status: Equatable { case ready, unavailable, lost, unsafe }
  let target: BluetoothHeadsetSnapshot
  let observer: any BluetoothFormatObservation
  private let queue: DispatchQueue
  private let deadline: ContinuousClock.Instant
  private let prepared = OSAllocatedUnfairLock(initialState: false)
  private let cancelled = OSAllocatedUnfairLock(initialState: false)
  private let handle = OSAllocatedUnfairLock<Handle?>(initialState: nil)
  private let failed = OSAllocatedUnfairLock(initialState: false)
  private let authorityLost = OSAllocatedUnfairLock(initialState: false)
  private let recording = OSAllocatedUnfairLock(initialState: false)
  private let closed = DispatchGroup()

  var lost: Bool { authorityLost.withLock { $0 } }

  func allowRecording(_ active: Bool) {
    recording.withLock { $0 = active }
  }

  init(
    pair: BluetoothHeadsetSnapshot, observer: any BluetoothFormatObservation, queue: DispatchQueue,
    deadline: ContinuousClock.Instant
  ) {
    self.deadline = deadline
    target = pair
    self.observer = observer
    self.queue = queue
    closed.enter()
  }

  var stopping: Bool { cancelled.withLock { $0 } }

  private var permitted: Bool {
    !stopping && !observer.invalidated && observer.profileEvents == 1
      && prepared.withLock { $0 || .now < deadline }
  }

  func confirmPrepared() -> Bool {
    guard permitted else { return false }
    prepared.withLock { $0 = true }
    return true
  }

  private func matches(_ sample: Sample) -> Bool {
    let p = sample.pair
    return p.input == target.input && p.inputUID == target.inputUID
      && p.output == target.output && p.outputUID == target.outputUID
  }

  /// Native verification and actual process membership are independent.
  /// Never use the device's running flag by itself as proof of a silent client.
  private func inspect(_ read: @Sendable (AudioDeviceID) -> Sample?) -> Status {
    guard permitted else { return .unavailable }
    let capturing = recording.withLock { $0 }
    guard let link = handle.withLock({ $0 }), link.valid() else {
      if stopping { return .unavailable }
      authorityLost.withLock { $0 = true }
      return .lost
    }
    guard let sample = read(target.input), matches(sample), sample.pair.high,
      sample.pair.activity == .own,
      let local = sample.clients.local, sample.clients.running,
      let p = sample.clients.processes[local], p.running, p.inputs == [target.input],
      !p.recording || capturing || recording.withLock({ $0 })
    else {
      // Retain the veto even if cancellation wins the race to the main actor.
      authorityLost.withLock { $0 = true }
      return .lost
    }
    guard permitted else { return .unavailable }
    observer.setVerifiedStandby(local)
    return .ready
  }

  func start(
    open: @escaping FastBluetoothOpen, read: @escaping @Sendable (AudioDeviceID) -> Sample?,
    completion: @escaping @MainActor @Sendable (Status) -> Void
  ) {
    queue.async { [self] in
      let status: Status
      do {
        guard permitted else {
          Task { @MainActor in completion(.unavailable) }
          return
        }
        // A competing client may vanish before Stop completes. Never
        // let a subsequent quiet sample erase the observed conflict.
        guard let snapshot = read(target.input), matches(snapshot),
          snapshot.pair.activity != .foreign
        else {
          authorityLost.withLock { $0 = true }
          Task { @MainActor in completion(.lost) }
          return
        }
        guard snapshot.pair.high, snapshot.pair.activity == .idle,
          !observer.pendingActivity, permitted
        else {
          Task { @MainActor in completion(.unavailable) }
          return
        }
        if let token = try open(
          target.input, target.inputUID, { [weak self] in self?.permitted == true })
        {
          handle.withLock { $0 = token }
          status = inspect(read)
        } else {
          status = .unavailable
        }
      } catch {
        failed.withLock { $0 = true }
        status = .unsafe
      }
      Task { @MainActor in completion(status) }
    }
  }

  func check(
    read: @escaping @Sendable (AudioDeviceID) -> Sample?,
    completion: @escaping @MainActor @Sendable (Status) -> Void
  ) {
    queue.async { [self] in
      let status = inspect(read)
      Task { @MainActor in completion(status) }
    }
  }

  func stop(_ completion: @escaping @MainActor @Sendable (Bool) -> Void) {
    guard
      cancelled.withLock({ value in
        defer { value = true }
        return !value
      })
    else { return }
    observer.setVerifiedStandby(nil)
    queue.async { [self] in
      let token = handle.withLock { handle in
        defer { handle = nil }
        return handle
      }
      if token?.stop() == false { failed.withLock { $0 = true } }
      // Clear again in case a previously submitted check completed during revocation.
      observer.setVerifiedStandby(nil)
      let safe = !failed.withLock { $0 }
      closed.leave()
      Task { @MainActor in completion(safe) }
    }
  }

  /// Only used by the final bounded quit drain. The worker never needs
  /// the main actor for Stop, Destroy or signalling this group.
  func waitForClose(until deadline: ContinuousClock.Instant) -> Bool {
    let remaining = ContinuousClock.now.duration(to: deadline).components
    let seconds = max(0, Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18)
    return closed.wait(timeout: .now() + seconds) == .success && !failed.withLock { $0 }
  }
}
