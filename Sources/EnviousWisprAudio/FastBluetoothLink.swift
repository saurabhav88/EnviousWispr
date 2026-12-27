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
  /// unsettled: the connection is open, but Core Audio could not give one clear answer yet.
  /// playing: another app plays while the headset has low call sound. This is not a failure.
  /// dropped: the headset closed its voice connection itself, but still shows call mode.
  enum Status: Equatable { case ready, unsettled, playing, dropped, unavailable, lost, unsafe }
  let target: BluetoothHeadsetSnapshot
  private let watch: OSAllocatedUnfairLock<any BluetoothFormatObservation>
  var observer: any BluetoothFormatObservation { watch.withLock { $0 } }
  private let queue: DispatchQueue
  private let deadline: ContinuousClock.Instant
  private let prepared = OSAllocatedUnfairLock(initialState: false)
  private let cancelled = OSAllocatedUnfairLock(initialState: false)
  private let handle = OSAllocatedUnfairLock<Handle?>(initialState: nil)
  private let failed = OSAllocatedUnfairLock(initialState: false)
  private let authorityLost = OSAllocatedUnfairLock(initialState: false)
  private let recording = OSAllocatedUnfairLock(initialState: false)
  private let closed = DispatchGroup()
  private let live = OSAllocatedUnfairLock(initialState: false)

  /// The last ready answer had good sound. The target can be older than the change to it.
  var high: Bool { live.withLock { $0 } }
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
    watch = OSAllocatedUnfairLock(initialState: observer)
    self.queue = queue
    closed.enter()
  }

  /// #5416. An unexplained notice ends one observer, not the open connection.
  func adopt(_ observer: any BluetoothFormatObservation) {
    watch.withLock { $0 = observer }
  }

  var stopping: Bool { cancelled.withLock { $0 } }

  private var active: Bool { !stopping && prepared.withLock { $0 || .now < deadline } }

  /// Only the opening depends on an uninterrupted observer. Once open, the fresh
  /// native and client checks in inspect decide whether the connection is still ours.
  private var permitted: Bool {
    active
      && (prepared.withLock { $0 } || (!observer.invalidated && observer.profileEvents == 1))
  }

  func confirmPrepared() -> Bool {
    guard permitted else { return false }
    prepared.withLock { $0 = true }
    return true
  }

  /// The low call sound makes music sound worse. Give the sound back. Only the live rate
  /// can decide this: a two-way headset can also be held at the lower one.
  /// macOS does not open a voice connection again while a microphone stays open, so a
  /// connection that the headset closed gives only silence to the next dictation.
  private func mustYield(_ sample: Sample) -> Status? {
    guard sample.pair.mode == .call, !sample.pair.goodSound else { return nil }
    if observer.voiceChanged { return .dropped }
    return sample.clients.playingElsewhere ? .playing : nil
  }

  private func matches(_ sample: Sample) -> Bool {
    let p = sample.pair
    return p.input == target.input && p.inputUID == target.inputUID
      && p.output == target.output && p.outputUID == target.outputUID
  }

  /// Native verification and actual process membership are independent.
  /// Never use the device's running flag by itself as proof of a silent client.
  private func inspect(_ read: @Sendable (AudioDeviceID) -> Sample?) -> Status {
    guard active else { return .unavailable }
    guard let link = handle.withLock({ $0 }) else { return .unavailable }
    // Our own take can still show as recording just after its stop, and another app
    // can be between two states. Neither one is evidence that the connection is lost.
    var last: Sample?
    var registered = false
    for attempt in 0..<Self.attempts {
      if attempt > 0 { Thread.sleep(forTimeInterval: 0.02) }
      guard active else { return .unavailable }
      let capturing = recording.withLock { $0 }
      registered = link.valid()
      last = read(target.input)
      guard let sample = last else { continue }
      // A clear answer needs no second look. A press can be waiting for this queue.
      if sample.pair.activity == .foreign {
        // Retain the veto even if cancellation wins the race to the main actor.
        authorityLost.withLock { $0 = true }
        return .lost
      }
      if sample.pair.mode == .music || !matches(sample) { break }
      if let yielded = mustYield(sample) { return yielded }
      guard registered else { continue }
      if matches(sample), sample.pair.activity == .own,
        let local = sample.clients.local, sample.clients.running,
        let p = sample.clients.processes[local], p.running, p.inputs == [target.input],
        !p.recording || capturing || recording.withLock({ $0 })
      {
        guard active else { return .unavailable }
        observer.setVerifiedStandby(local)
        live.withLock { $0 = sample.pair.high }
        return .ready
      }
    }
    guard active else { return .unavailable }
    guard last != nil else { return registered ? .unsettled : .lost }
    // When only our own registration ended, nobody took the mic. Close it. The switch
    // back to music still needs its own strict check.
    if registered { authorityLost.withLock { $0 = true } }
    return .lost
  }

  private static let attempts = 5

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
        var first: Sample?
        // The microphone of our own dictation can still show just after it closed.
        for attempt in 0..<Self.attempts where first == nil || first?.pair.activity == .own {
          if attempt > 0 { Thread.sleep(forTimeInterval: 0.02) }
          first = read(target.input)
        }
        guard let snapshot = first else {
          // Nothing is open and nobody was seen. This is not a reason to give up the return.
          Task { @MainActor in completion(.unavailable) }
          return
        }
        guard matches(snapshot), snapshot.pair.activity != .foreign else {
          authorityLost.withLock { $0 = true }
          Task { @MainActor in completion(.lost) }
          return
        }
        if let yielded = mustYield(snapshot) {
          Task { @MainActor in completion(yielded) }
          return
        }
        guard snapshot.pair.mode == .call, snapshot.pair.activity == .idle,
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
