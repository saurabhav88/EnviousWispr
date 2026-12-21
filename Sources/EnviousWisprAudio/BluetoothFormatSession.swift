import CoreAudio
import EnviousWisprCore
import Foundation
import os

// #5416. All reads and listeners are installed on the effects queue. Only the
// small, synchronously invalidatable observation flags cross that boundary.
protocol BluetoothFormatObservation: AnyObject, Sendable {
  var invalidated: Bool { get }
  var profileEvents: Int { get }
  var sawProfileNotice: Bool { get }
  var pendingActivity: Bool { get }
  func beginCommand(profileEvents expected: Int) -> Bool
  func confirmChange(profileEvents goal: Int) -> Bool
  func stop()
}

extension BluetoothHeadsetObservation: BluetoothFormatObservation {}

/// One owner per AudioUnitLane. A take, a physical mic unit and a speaker hold
/// have different ends. The last positive completion schedules a return check.
@MainActor
package final class BluetoothFormatSession {
  typealias Snapshot = BluetoothHeadsetSnapshot
  struct Hardware: Sendable {
    let sample: @Sendable (AudioDeviceID) -> Snapshot.Reading?
    let observe:
      @Sendable (Snapshot.Reading, @escaping @Sendable () -> Void) -> (any BluetoothFormatObservation)?
    let request: @Sendable (UInt32, Bool) -> Int32

    func read(_ input: AudioDeviceID) -> Snapshot? { sample(input)?.pair }
  }

  package struct Speakers: Sendable {
    let reserve: @MainActor @Sendable (String, UUID, @escaping @Sendable () -> Bool) -> Bool
    let finish: @MainActor @Sendable (UUID) -> Void
    let manage: @MainActor @Sendable (String?) -> Void

    package init(
      reserve:
        @escaping @MainActor @Sendable (String, UUID, @escaping @Sendable () -> Bool) -> Bool,
      finish: @escaping @MainActor @Sendable (UUID) -> Void,
      manage: @escaping @MainActor @Sendable (String?) -> Void
    ) {
      self.reserve = reserve
      self.finish = finish
      self.manage = manage
    }
  }

  // Only this lock crosses from a gesture or speaker decision to a worker.
  // A timeout can withdraw uncommitted work, never retract an issued write.
  final class Ticket: Sendable {
    let id = UUID()
    let input: AudioDeviceID
    let entering: Bool
    let origin: UUID?
    private enum Phase { case preparing, revoked, issued, disowned }
    private let phase = OSAllocatedUnfairLock(initialState: Phase.preparing)

    init(input: AudioDeviceID, entering: Bool, origin: UUID? = nil) {
      self.origin = origin
      self.input = input
      self.entering = entering
    }

    @discardableResult
    func withdraw() -> Bool {
      phase.withLock {
        guard $0 != .issued, $0 != .disowned else { return false }
        $0 = .revoked
        return true
      }
    }

    // Sleep or failed cleanup cannot retract a submitted command. Keep its
    // fence until settlement, without granting a right to reverse it.
    func disown() {
      phase.withLock { if $0 == .issued { $0 = .disowned } }
    }

    var ownsEntry: Bool { entering && phase.withLock { $0 == .issued } }

    func commit(
      _ observation: any BluetoothFormatObservation, before deadline: ContinuousClock.Instant,
      permission: RevocableStartPermission?
    ) -> Bool {
      phase.withLock { value in
        guard value == .preparing, .now < deadline,
          observation.beginCommand(profileEvents: entering ? 0 : 1)
        else { return false }
        if entering {
          guard permission?.claim(before: deadline) == true else { return false }
        }
        value = .issued
        return true
      }
    }
  }

  /// A single physical open, retained by the lane job even if the caller has
  /// gone away. Dropping the final reference before allocation proves that no
  /// late native worker can still bind. Allocated claims require a safe report.
  final class Claim: Sendable {
    let id = UUID()
    let permission: RevocableStartPermission?
    let conflict: AudioDeviceID?
    // Eligibility can disappear during a return. A release must still be
    // able to withdraw the original press while it waits for that return.
    let mayOffer: Bool
    #if DEBUG
      private let trialFlag = OSAllocatedUnfairLock(initialState: false)
      var trial: Bool { trialFlag.withLock { $0 } }
      func markTrial() { trialFlag.withLock { $0 = true } }
    #else
      var trial: Bool { false }
    #endif
    private let owner: BluetoothFormatSession
    private let allocation = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
    private let selected = OSAllocatedUnfairLock<AudioDeviceID?>(initialState: nil)

    init(
      _ owner: BluetoothFormatSession, _ permission: RevocableStartPermission?,
      conflict: AudioDeviceID?, mayOffer: Bool
    ) {
      self.mayOffer = mayOffer
      self.owner = owner
      self.permission = permission
      self.conflict = conflict
    }

    func select(_ device: AudioDeviceID) {
      selected.withLock { $0 = device }
      Task { @MainActor [owner, id] in owner.selected(id, device) }
    }

    func allocated(_ generation: UInt64) {
      allocation.withLock { $0 = generation }
    }

    func retired(_ generation: UInt64, safe: Bool) {
      let matches = allocation.withLock { $0 == generation }
      let device = selected.withLock { $0 }
      Task { @MainActor [owner, id] in owner.closed(id, input: device, safe: safe && matches) }
    }

    deinit {
      guard allocation.withLock({ $0 == nil }) else { return }
      #if DEBUG
        if trial { AudioCaptureManager.btRouteLog("Bluetooth format: test no native allocation") }
      #endif
      let device = selected.withLock { $0 }
      Task { @MainActor [owner, id] in owner.closed(id, input: device, safe: true) }
    }
  }

  struct Target: Sendable {
    let input: AudioDeviceID
    let uid: String
    let followsDefault: Bool
  }

  enum Admission: Sendable { case ready, cancelled, expired }

  private struct Interval: Sendable {
    let baseline: Snapshot
    let observer: any BluetoothFormatObservation
  }

  private let queue = DispatchQueue(label: "com.enviouswispr.bluetooth-format", qos: .userInitiated)
  private var hardware: Hardware?
  private var speakers: Speakers?
  private var claims: [UUID: AudioDeviceID] = [:]
  // PTT registers under its press ID before prewarming. The later session
  // takes over the same intent before the coordinator publishes recording.
  private var speakerIntents: [String: UUID] = [:]
  private var meeting = false
  private var quitting = false
  private var owned: Interval?
  private var ticket: Ticket?
  private var reserved: UUID?
  private var uncertain: Interval?
  private var checkingUncertain = false
  // A final device notice can arrive while the worker still holds a stale
  // reading. Consume it on completion instead of waiting for another notice.
  private var observationRevision: UInt64 = 0
  #if DEBUG
    var onStageForTesting: ((String) -> Void)?
    private var cancelTrialUntil: ContinuousClock.Instant?
    private var heldTrial: UUID?

    func armCancellationTrial() -> Bool {
      guard hardware != nil, !quitting, !meeting, ticket == nil, owned == nil,
        claims.isEmpty, !debugArmed, !otherTrialActive
      else { return false }
      cancelTrialUntil = .now + .seconds(30)
      return true
    }
    private var debugArmed: Bool { cancelTrialUntil.map { .now < $0 } ?? false }
    private var otherTrialActive: Bool { heldTrial != nil }
  #endif
  private var suspended: [UUID: @MainActor (Admission) -> Void] = [:]

  nonisolated init() {}

  package func install(
    speakers: Speakers, request: @escaping @Sendable (UInt32, Bool) -> Int32
  ) {
    guard BluetoothHeadsetSnapshot.isSupportedSystem else { return }
    install(
      speakers: speakers,
      hardware: Hardware(
        sample: { BluetoothHeadsetSnapshot.read(input: $0) },
        observe: { BluetoothHeadsetObservation(initial: $0, changed: $1) },
        request: request))
  }

  func install(speakers: Speakers, hardware: Hardware) {
    guard self.hardware == nil else { return }
    self.speakers = speakers
    self.hardware = hardware
  }

  func register(_ permission: RevocableStartPermission?) -> Claim? {
    guard hardware != nil else { return nil }
    let candidate =
      permission != nil && !quitting && !meeting && ticket == nil && owned == nil
    let claim = Claim(self, permission, conflict: ticket?.input, mayOffer: candidate)
    claims[claim.id] = kAudioObjectUnknown
    withdrawProposed()
    return claim
  }

  private func selected(_ id: UUID, _ input: AudioDeviceID) {
    guard claims[id] != nil else { return }
    claims[id] = input
    considerReturn()
  }

  private func closed(_ id: UUID, input: AudioDeviceID?, safe: Bool) {
    guard let selected = claims.removeValue(forKey: id) else { return }
    let device = input ?? selected
    if !safe && (device == owned?.baseline.input || device == ticket?.input) {
      invalidate()
    } else {
      considerReturn()
    }
    #if DEBUG
      onStageForTesting?("claim ended")
    #endif
  }

  func speakerStarted(_ take: String, permission: RevocableStartPermission?) {
    guard hardware != nil else { return }
    let identity = permission?.speakerID ?? UUID()
    if permission != nil { speakerIntents.removeValue(forKey: identity.uuidString) }
    speakerIntents[take] = identity
    // A different start wins over any not-yet-issued command. A live hold,
    // including one for this press, must independently clear the speaker gate.
    withdrawProposed()
  }

  private func canOffer(_ permission: RevocableStartPermission?) -> Bool {
    guard let permission, !permission.isRevoked, speakerIntents.count == 1 else { return false }
    return speakerIntents.values.first == permission.speakerID
  }

  func speakerHandedOff(_ take: String) {
    guard speakerIntents.removeValue(forKey: take) != nil else { return }
    considerReturn()
  }

  package func speakerChanged() { considerReturn() }

  package func meetingChanged(_ active: Bool) {
    meeting = active
    if active { withdrawProposed() } else { considerReturn() }
  }

  package func closeAdmission() {
    quitting = true
    #if DEBUG
      cancelTrialUntil = nil
    #endif
    wake(.cancelled)
    withdrawProposed()
  }

  package func reopenAdmission() {
    quitting = false
    // Do not resurrect a pre-quit ticket on a late native or media completion.
    if owned != nil || ticket != nil { invalidate() }
  }

  func invalidate() {
    wake(.cancelled)
    withdrawProposed()
    if let ticket {
      ticket.disown()
    } else {
      forgetInterval()
    }
  }

  private func forgetInterval() {
    let prior = owned
    owned = nil
    prior?.observer.stop()
    speakers?.manage(nil)
  }

  private func withdrawProposed() {
    guard let ticket, ticket.withdraw() else { return }
    finish(ticket, .ready)
  }

  func abandon(_ claim: Claim) {
    claim.permission?.revoke()
    cancelWait(claim.id)
  }

  private func wake(_ outcome: Admission) {
    let jobs = suspended
    suspended.removeAll()
    for job in jobs.values { job(outcome) }
  }

  private func finish(_ command: Ticket, _ outcome: Admission) {
    guard ticket === command else { return }
    ticket = nil
    if reserved == command.id {
      reserved = nil
      speakers?.finish(command.id)
    }
    wake(outcome)
  }

  private func otherUsers(_ input: AudioDeviceID, except: UUID? = nil) -> Bool {
    claims.contains { key, value in
      key != except && (value == kAudioObjectUnknown || value == input)
    }
  }

  /// The native open has already returned its slot. Deadlines and cancellation
  /// never depend on the serial device queue answering.
  func admit(_ claim: Claim, target: Target, deadline: ContinuousClock.Instant) async -> Admission {
    let input = target.input
    guard !quitting, !Task.isCancelled, claim.permission?.isRevoked != true else {
      return .cancelled
    }
    guard .now < deadline else { return .expired }
    claims[claim.id] = input
    let mayEnter =
      claim.mayOffer && canOffer(claim.permission) && !meeting
      && owned == nil && ticket == nil
      && !otherUsers(input, except: claim.id) && deadline - .now >= .milliseconds(1750)
    if !mayEnter && ticket?.input != input { return .ready }
    let id = claim.id
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        let expiry = Task { @MainActor [weak self] in
          try? await Task.sleep(until: deadline, clock: .continuous)
          guard !Task.isCancelled else { return }
          self?.suspended.removeValue(forKey: id)?(.expired)
          #if DEBUG
            if self?.heldTrial == id { self?.heldTrial = nil }
          #endif
        }
        suspended[id] = { outcome in
          expiry.cancel()
          let withdrawn = claim.trial || claim.permission?.isRevoked == true
          continuation.resume(returning: withdrawn && outcome == .ready ? .cancelled : outcome)
        }
        claim.permission?.whenRevoked { [weak self] in
          Task { @MainActor in self?.cancelWait(id) }
        }
        if mayEnter, let permission = claim.permission {
          #if DEBUG
            // Only the provisional shortcut intent can consume the arm. Direct
            // starts have a take ID. Bind before checking hardware or speakers
            // so a refusal or cutoff cannot turn a silent test into recording.
            let press = permission.speakerID
            if debugArmed && speakerIntents[press.uuidString] == press && !permission.isRevoked {
              claim.markTrial()
              cancelTrialUntil = nil
            }
          #endif
          let command = Ticket(input: input, entering: true, origin: id)
          ticket = command
          let cutoff = min(deadline, .now + .milliseconds(250))
          Task { @MainActor [weak self] in
            try? await Task.sleep(until: cutoff, clock: .continuous)
            guard let self, ticket === command else { return }
            withdrawProposed()
          }
          Task { await enter(command, permission, target, cutoff, claim: claim) }
        }
        if Task.isCancelled || claim.permission?.isRevoked == true { cancelWait(id) }
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.cancelWait(id) }
    }
  }

  private func cancelWait(_ id: UUID) {
    guard let waiter = suspended.removeValue(forKey: id) else { return }
    waiter(.cancelled)
    if ticket?.origin == id { withdrawProposed() }
    #if DEBUG
      if heldTrial == id {
        heldTrial = nil
        log("test cancelled before allocation")
      }
    #endif
  }

  private func onQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    // One enqueued invocation, one resume. No cancellation resumption here.
    await withUnsafeContinuation { continuation in
      queue.async { continuation.resume(returning: work()) }
    }
  }

  private func reserve(_ pair: Snapshot, command: Ticket) -> Bool {
    guard let speakers, ticket === command, !quitting, !meeting,
      speakers.reserve(
        pair.outputUID, command.id,
        { [weak self] in
          guard command.withdraw() else { return false }
          Task { @MainActor in self?.finish(command, .ready) }
          return true
        })
    else { return false }
    reserved = command.id
    return true
  }

  private func enter(
    _ command: Ticket, _ permission: RevocableStartPermission, _ target: Target,
    _ cutoff: ContinuousClock.Instant, claim: Claim
  ) async {
    guard let hardware, ticket === command else { return }
    let interval = await onQueue { [weak self] () -> Interval? in
      guard let first = hardware.sample(target.input), first.pair.inputUID == target.uid,
        first.pair.eligible, .now < cutoff, !permission.isRevoked,
        let observer = hardware.observe(
          first,
          { [weak self] in
            Task { @MainActor in self?.changed() }
          })
      else { return nil }
      return Interval(baseline: first.pair, observer: observer)
    }
    guard let interval, .now < cutoff, reserve(interval.baseline, command: command) else {
      interval?.observer.stop()
      finish(command, .ready)
      return
    }
    let result = await issue(command, interval, hardware, permission, cutoff)
    guard ticket === command else {
      interval.observer.stop()
      return
    }
    switch result {
    case .settled(let live):
      guard command.ownsEntry else {
        interval.observer.stop()
        finish(command, .ready)
        return
      }
      owned = interval
      speakers?.manage(interval.baseline.outputUID)
      log(live.high ? "entry confirmed" : "entry degraded")
      #if DEBUG
        if claim.trial, live.high, let id = command.origin,
          let waiter = suspended.removeValue(forKey: id)
        {
          // The next real stop cancels this waiter. Neither an unexpected
          // completion nor the deadline can allocate a native unit.
          finish(command, .ready)
          heldTrial = id
          suspended[id] = waiter
          log("test awaiting release before allocation")
          return
        }
      #endif
      finish(command, .ready)
      considerReturn()
    case .bypassed, .refused:
      interval.observer.stop()
      finish(command, .ready)
    case .unknown(let accepted):
      // A failed setter and a coincident external switch confer no ownership,
      // even when the later device readings look exactly like our target.
      if !accepted { command.disown() }
      quarantine(command, interval)
    }
  }

  /// A new prepare replaces a pending return. Confirmed local users defer it;
  /// losing the physical route or observation permanently revokes the inverse.
  private func considerReturn() {
    guard let interval = owned, ticket == nil else { return }
    let watch = interval.observer
    if watch.invalidated || watch.profileEvents != 1 {
      forgetInterval()
      log("return authority lost")
      return
    }
    let input = interval.baseline.input
    guard !quitting, !meeting, !watch.pendingActivity,
      !otherUsers(input), speakerIntents.isEmpty, let hardware
    else { return }
    let command = Ticket(input: input, entering: false)
    ticket = command
    guard reserve(interval.baseline, command: command) else {
      ticket = nil
      return
    }
    let revision = observationRevision
    Task {
      let result = await issue(command, interval, hardware, nil, .now + .seconds(1))
      guard ticket === command else { return }
      switch result {
      case .settled(let restored):
        log(restored.inputHz == 24_000 ? "return confirmed" : "music restored, input rate changed")
        forgetInterval()
        finish(command, .ready)
      case .refused:
        log("return refused")
        forgetInterval()
        finish(command, .ready)
      case .bypassed:
        // No write. Pending own I/O or a membership scan wakes us on change.
        finish(command, .ready)
        if interval.observer.invalidated || interval.observer.profileEvents != 1 {
          forgetInterval()
        } else if revision != observationRevision {
          considerReturn()
        }
      case .unknown:
        quarantine(command, interval)
      }
    }
  }

  private enum Result: Sendable {
    case settled(Snapshot)
    case bypassed, refused, unknown(accepted: Bool)
  }

  private func issue(
    _ command: Ticket, _ interval: Interval, _ hardware: Hardware,
    _ permission: RevocableStartPermission?, _ deadline: ContinuousClock.Instant
  ) async -> Result {
    await onQueue {
      let watch = interval.observer
      let initial = interval.baseline
      let entering = command.entering
      guard let pair = hardware.read(initial.input), Self.samePair(initial, pair) else {
        return entering ? .bypassed : .refused
      }
      if !entering && (pair.activity == .foreign || pair.mode != .call) { return .refused }
      guard pair.activity == .idle, !entering || pair == initial,
        command.commit(watch, before: deadline, permission: permission)
      else { return .bypassed }

      // Only this worker touches the format property. A successful setter alone
      // cannot authorize capture, another command, or the next speaker write.
      #if DEBUG
        AudioCaptureManager.btRouteLog(
          entering ? "Bluetooth format: requesting entry" : "Bluetooth format: requesting return")
      #endif
      let status = hardware.request(initial.output, entering)
      #if DEBUG
        AudioCaptureManager.btRouteLog("Headset observation: request status=\(status)")
      #endif
      if status != 0 {
        guard let after = hardware.read(initial.input), pair == after,
          !watch.invalidated, !watch.pendingActivity, watch.profileEvents == (entering ? 0 : 1)
        else { return .unknown(accepted: false) }
        return .refused
      }
      let goal = entering ? 1 : 2
      let until = ContinuousClock.now + .seconds(1)
      var prior: Snapshot?
      repeat {
        guard !watch.invalidated, watch.profileEvents <= goal else {
          return .unknown(accepted: true)
        }
        if !watch.pendingActivity, watch.profileEvents == goal,
          let sample = hardware.read(initial.input), Self.samePair(initial, sample),
          !watch.invalidated, !watch.pendingActivity, watch.profileEvents == goal
        {
          guard sample.activity == .idle, sample.mode == (entering ? .call : .music) else {
            command.disown()
            return .unknown(accepted: true)
          }
          if sample == prior, watch.confirmChange(profileEvents: goal) {
            return .settled(sample)
          }
          prior = sample
        } else {
          prior = nil
        }
        // Only the private queue waits for the second corroborating sample.
        Thread.sleep(forTimeInterval: 0.01)
      } while .now < until
      return .unknown(accepted: true)
    }
  }

  private nonisolated static func samePair(_ a: Snapshot, _ b: Snapshot) -> Bool {
    a.input == b.input && a.output == b.output && a.inputUID == b.inputUID
      && a.outputUID == b.outputUID
  }

  private func quarantine(_ command: Ticket, _ interval: Interval) {
    // An accepted write can take effect after its caller times out. Do not
    // infer ownership from its target rate or release this route on a timer.
    uncertain = interval
    log("unsettled")
    changed()
  }

  private func changed() {
    observationRevision &+= 1
    guard let interval = uncertain, let command = ticket, let hardware else {
      considerReturn()
      return
    }
    guard !checkingUncertain else { return }
    checkingUncertain = true
    let revision = observationRevision
    Task {
      let settled = await onQueue {
        let watch = interval.observer
        let id = interval.baseline.input
        // A lost first read is not a lost callback. Resolve only the bind
        // fence from two subsequent target readings, never the inverse right.
        guard watch.sawProfileNotice, !watch.pendingActivity,
          let a = hardware.read(id), Self.samePair(a, interval.baseline)
        else { return false }
        Thread.sleep(forTimeInterval: 0.02)
        guard let b = hardware.read(id), a == b, !watch.pendingActivity,
          b.activity == .idle, b.mode == (command.entering ? .call : .music)
        else { return false }
        return true
      }
      checkingUncertain = false
      guard ticket === command else { return }
      guard revision == observationRevision else {
        changed()
        return
      }
      guard settled else { return }
      uncertain = nil
      let watch = interval.observer
      if command.ownsEntry && watch.confirmChange(profileEvents: 1) {
        owned = interval
        speakers?.manage(interval.baseline.outputUID)
      } else {
        watch.stop()
        owned = nil
        speakers?.manage(nil)
      }
      finish(command, .ready)
      considerReturn()
    }
  }

  private func log(_ stage: String) {
    #if DEBUG
      onStageForTesting?(stage)
    #endif
    AudioCaptureManager.btRouteLog("Bluetooth format: \(stage)")
  }
}
