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
  var voiceChanged: Bool { get }
  var pendingActivity: Bool { get }
  func beginCommand(profileEvents expected: Int) -> Bool
  func confirmChange(profileEvents goal: Int) -> Bool
  func stop()
  func setVerifiedStandby(_ local: AudioObjectID?)
}

extension BluetoothFormatObservation {
  func setVerifiedStandby(_ local: AudioObjectID?) {}
}

extension BluetoothHeadsetObservation: BluetoothFormatObservation {}

/// #5416. What the mode did since the last dictation, for that dictation's usage row.
/// Counts and closed words only. Nothing reads it to make a decision.
package struct FastBluetoothTally: Sendable, Equatable {
  package enum Start: String, Sendable {
    case ready, unreadable, refused, unsettled, playing, dropped
    case micInUse = "mic_in_use"
    case notEligible = "not_eligible"
    case waitForQuiet = "wait_for_quiet"
    case lowRate = "low_rate"
    case linkUnavailable = "link_unavailable"
    case linkLost = "link_lost"
    case linkUnsafe = "link_unsafe"
  }
  package enum Return: String, Sendable { case restored, refused, lost }

  package static let empty = Self()

  /// The input UID of the headset that these facts are about. It never leaves this Mac.
  package var headset: String?
  /// The silent connection was ready when this dictation started.
  package var ready = false
  /// Accepted requests for the two-way mode. Each one can be heard in the music.
  package var switches = 0
  package var start: Start?
  package var giveBack: Return?
}

/// One owner per AudioUnitLane. A take, a physical mic unit and a speaker hold
/// have different ends. The last positive completion schedules a return check.
@MainActor
package final class BluetoothFormatSession {
  typealias Snapshot = BluetoothHeadsetSnapshot
  struct Hardware: Sendable {
    let sample: @Sendable (AudioDeviceID) -> Snapshot.Reading?
    let observe:
      @Sendable (Snapshot.Reading, @escaping @Sendable () -> Void) -> (
        any BluetoothFormatObservation
      )?
    let request: @Sendable (UInt32, Bool) -> Int32
    /// The way back to music for an ordinary headset: the output and its music rate.
    let restore: @Sendable (UInt32, Double) -> Int32
    /// macOS says that this device left. An unreadable device is not gone.
    let gone: @Sendable (AudioDeviceID) -> Bool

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
    let uid: String?
    private enum Phase { case preparing, revoked, issued, disowned }
    private let phase = OSAllocatedUnfairLock(initialState: Phase.preparing)

    init(input: AudioDeviceID, entering: Bool, origin: UUID? = nil, uid: String? = nil) {
      self.origin = origin
      self.uid = uid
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
    // Only these headsets have an early entry. A press on each other headset opens directly.
    let offers: Set<String>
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
      conflict: AudioDeviceID?, offers: Set<String>
    ) {
      self.offers = offers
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
      // A meeting opens its microphone without a permission. Only a dictation has one.
      let dictated = permission != nil
      Task { @MainActor [owner, id] in
        owner.closed(id, input: device, safe: safe && matches, dictated: dictated)
      }
    }

    deinit {
      guard allocation.withLock({ $0 == nil }) else { return }
      #if DEBUG
        if trial { AudioCaptureManager.btRouteLog("Bluetooth format: test no native allocation") }
      #endif
      let device = selected.withLock { $0 }
      Task { @MainActor [owner, id] in
        owner.closed(id, input: device, safe: true, dictated: false)
      }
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
    var observer: any BluetoothFormatObservation
    var playing = false
    /// An ordinary headset gets one silent connection for each dictation. After that, this
    /// interval can only give the music back.
    var mayLink = true
    /// We asked for call mode and got no exclusive proof in time. This gives no right to
    /// write. Only a renewal, which reads every client again, can give it.
    var unproven = false
    /// Until then a headset still in music mode can be on its way. Later it did not change.
    var pendingUntil: ContinuousClock.Instant?
    /// A dictation just used this connection. The next press can come at once.
    var afterTake = false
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
  private var reservedUntil = ContinuousClock.now
  private var uncertain: Interval?
  /// A Bose needed up to 1.9 seconds for the return. After this extra time it is over.
  var lateReturn: Duration = .seconds(2)
  var reservationMaxHold: Duration = .seconds(4)
  var workerFenceDuration: Duration = .seconds(2)
  private var checkingUncertain = false
  private var openLink: FastBluetoothOpen?
  private var standbyTarget: Target?
  private var standbyDeadline: ContinuousClock.Instant?
  private var link: FastBluetoothLink?
  private var checkingLink = false
  private var recheckLink = false
  private var standbyBlocked = false
  // A verified open link that a press can use, at any call rate.
  private var standbyReady = false
  // What Settings shows: the link also has the good sound of a two-way headset.
  private var shownReady = false
  private var nextPreparation = ContinuousClock.now
  private var preparationFailed = false
  // The current choice of the coordinator. It outlives one short preparation, so a
  // press that arrives first gets its connection as soon as its microphone closes.
  private var fastTarget: Target?
  private var renewing = false
  private var settling: Task<Void, Never>?
  private var settleAttempts = 0
  package var onStandbyChanged: ((Bool) -> Void)?
  private var formatEpoch: UInt64 = 0
  private var workerInFlightInput: AudioDeviceID?
  private var fencingWorker: (input: AudioDeviceID, until: ContinuousClock.Instant)?
  private var fencingWorkerTask: Task<Void, Never>?
  private var renewID: UInt64 = 0
  private var quarantineTimeoutTask: Task<Void, Never>?
  private var activeWorkerFenceInput: AudioDeviceID? {
    guard let fencingWorker, .now < fencingWorker.until else { return nil }
    return fencingWorker.input
  }
  /// The headsets that the person switched on and macOS does not block. No other headset
  /// can have its sound mode changed, by a press or in the background.
  package var enrolled: Set<String> = [] {
    didSet {
      let removed = oldValue.subtracting(enrolled)
      func gone(_ uid: String?) -> Bool { uid.map(removed.contains) == true }
      if gone(fastTarget?.uid) { fastTarget = nil }
      if gone(standbyTarget?.uid) || gone(link?.target.inputUID) { endStandby() }
      let removedEnteringTicket = ticket?.entering == true && gone(ticket?.uid)
      let removedQuarantined = uncertain != nil && gone(uncertain?.baseline.inputUID)
      let removedReturnTicket =
        ticket?.entering == false
        && (gone(owned?.baseline.inputUID) || gone(uncertain?.baseline.inputUID))
      if removedEnteringTicket { withdrawProposed() }
      if removedQuarantined || removedReturnTicket || (removedEnteringTicket && ticket != nil) {
        resetSessionState(keepWorkerFenceFor: workerInFlightInput)
      }
    }
  }
  /// Headsets that started at the lower quality while sound played. Trying again during
  /// playback would only interrupt the music again. Kept until the app quits.
  private var quietOnly: Set<String> = []
  /// Enrolled headsets without a two-way mode. The coordinator publishes the driver's answer.
  package var ordinary: Set<String> = []
  // A dictation just closed its microphone on this headset. macOS keeps the call
  // connection for about two seconds, and nobody has taken it over yet.
  private var justClosed: Target?
  // Dictations that ended with exact silence and still have an open microphone.
  private var endedSilent: Set<UUID> = []
  private var takeOver: UUID?
  private var tally = FastBluetoothTally()
  private var readyTakes: Set<String> = []
  /// Returns true when the dictation's usage row took the facts.
  package var onTakeStarted: ((String, FastBluetoothTally) -> Bool)?
  package var supportsStandby: Bool { openLink != nil && hardware != nil }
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
    speakers: Speakers, request: @escaping @Sendable (UInt32, Bool) -> Int32,
    restore: @escaping @Sendable (UInt32, Double) -> Int32,
    openLink: FastBluetoothOpen? = nil
  ) {
    guard BluetoothHeadsetSnapshot.isSupportedSystem else { return }
    self.openLink = openLink
    install(
      speakers: speakers,
      hardware: Hardware(
        sample: { BluetoothHeadsetSnapshot.read(input: $0) },
        observe: { BluetoothHeadsetObservation(initial: $0, changed: $1) },
        request: request, restore: restore,
        gone: { CoreAudioDeviceLiveness.classify(deviceID: $0, requireBoolean: true) == .removed }))
  }

  func install(speakers: Speakers, hardware: Hardware) {
    guard self.hardware == nil else { return }
    self.speakers = speakers
    self.hardware = hardware
  }

  #if DEBUG
    func installStandbyForTesting(_ open: @escaping FastBluetoothOpen) { openLink = open }
  #endif

  func register(_ permission: RevocableStartPermission?) -> Claim? {
    guard hardware != nil else { return nil }
    justClosed = nil
    if !standbyReady { endStandby() }
    link?.allowRecording(true)
    withdrawProposed()
    let candidate =
      permission != nil && !quitting && !meeting && !standbyBlocked && ticket == nil && owned == nil
    let claim = Claim(
      self, permission, conflict: ticket?.input ?? activeWorkerFenceInput ?? closingInput,
      offers: candidate ? enrolled.subtracting(ordinary) : [])
    claims[claim.id] = kAudioObjectUnknown
    return claim
  }

  private func selected(_ id: UUID, _ input: AudioDeviceID) {
    guard claims[id] != nil else { return }
    claims[id] = input
    if let link { link.allowRecording(otherUsers(link.target.input)) }
    considerReturn()
  }

  /// The microphone gave exact silence until the end of the dictation. A headset does that
  /// after it closed its voice connection, so there is nothing good to take over.
  func dictationEndedSilent() {
    guard let fastTarget else { return }
    endedSilent.formUnion(claims.filter { $0.value == fastTarget.input }.keys)
    log("dictation ended silent")
    guard ordinary.contains(fastTarget.uid) else { return }
    endStandby()
  }

  /// The next microphone can get a new voice connection only after our old link is closed.
  private var closingInput: AudioDeviceID? {
    guard let link, link.stopping else { return nil }
    return link.target.input
  }

  private func closed(_ id: UUID, input: AudioDeviceID?, safe: Bool, dictated: Bool) {
    guard let selected = claims.removeValue(forKey: id) else { return }
    let device = input ?? selected
    let silent = endedSilent.remove(id) != nil
    if safe, dictated, !silent, let fastTarget, fastTarget.input == device {
      if owned == nil { justClosed = fastTarget }
      if let owned, owned.baseline.input == device, !owned.observer.voiceChanged {
        self.owned?.mayLink = true
        self.owned?.afterTake = true
      }
    }
    if owned?.unproven == true, owned?.baseline.input == device {
      // The slow rechecks during the take are over. Look before the connection drops.
      settling?.cancel()
      settling = nil
      settleAttempts = 0
    }
    if let link {
      link.allowRecording(otherUsers(link.target.input))
      if safe { verifyLink() }
    }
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
    let readyAtPress = readyTakes.remove(identity.uuidString) != nil
    speakerIntents[take] = identity
    if standbyReady || readyAtPress { readyTakes.insert(take) }
    if !standbyReady { endStandby() }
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
    tally.ready = readyTakes.remove(take) != nil
    if onTakeStarted?(take, tally) == true { tally = .init() }
    considerReturn()
  }

  package func speakerChanged() { considerReturn() }

  package func meetingChanged(_ active: Bool) {
    meeting = active
    if active {
      justClosed = nil
      endStandby()
      withdrawProposed()
      if uncertain != nil {
        resetSessionState(keepWorkerFenceFor: workerInFlightInput)
      }
    } else {
      considerReturn()
    }
  }

  package func closeAdmission() {
    quitting = true
    endStandby()
    #if DEBUG
      cancelTrialUntil = nil
    #endif
    wake(.cancelled)
    withdrawProposed()
    if uncertain != nil && workerInFlightInput == nil {
      resetSessionState(wakeOutcome: .cancelled)
    }
  }

  package func reopenAdmission() {
    quitting = false
    // Do not resurrect a pre-quit ticket on a late native or media completion.
    if owned != nil || ticket != nil { invalidate() }
  }

  func invalidate() {
    resetSessionState(keepWorkerFenceFor: workerInFlightInput, wakeOutcome: .cancelled)
  }

  private func clearWorkerFence(matching input: AudioDeviceID? = nil) {
    if let input, fencingWorker?.input != input { return }
    let hadFence = fencingWorker != nil
    fencingWorker = nil
    fencingWorkerTask?.cancel()
    fencingWorkerTask = nil
    if hadFence {
      wake(quitting ? .cancelled : .ready)
    }
  }

  private func resetSessionState(
    keepWorkerFenceFor input: AudioDeviceID? = nil, wakeOutcome: Admission? = nil
  ) {
    let resolvedWake = wakeOutcome ?? (quitting ? .cancelled : .ready)
    formatEpoch &+= 1
    quarantineTimeoutTask?.cancel()
    quarantineTimeoutTask = nil
    fencingWorkerTask?.cancel()
    fencingWorkerTask = nil
    uncertain = nil
    checkingUncertain = false
    justClosed = nil
    takeOver = nil
    renewing = false
    if let input {
      let deadline = ContinuousClock.now + workerFenceDuration
      let epoch = formatEpoch
      fencingWorker = (input, deadline)
      fencingWorkerTask = Task { @MainActor [weak self] in
        try? await Task.sleep(until: deadline, clock: .continuous)
        guard !Task.isCancelled, let self, self.formatEpoch == epoch,
          self.fencingWorker?.input == input
        else { return }
        self.clearWorkerFence(matching: input)
      }
    } else {
      fencingWorker = nil
    }
    if let activeTicket = ticket {
      activeTicket.withdraw()
      activeTicket.disown()
      ticket = nil
      if reserved == activeTicket.id {
        reserved = nil
        speakers?.finish(activeTicket.id)
      }
    }
    endStandby()
    forgetInterval()
    wake(resolvedWake)
  }

  private func forgetInterval() {
    let prior = owned
    owned = nil
    settling?.cancel()
    settling = nil
    settleAttempts = 0
    prior?.observer.stop()
    speakers?.manage(nil)
    endReservation()
  }

  /// The press can record, but the headset has not answered yet. Keep the speaker controls
  /// reserved until a renewal sees the new mode, or until the usual limit.
  private func releasePending(_ command: Ticket) {
    guard ticket === command else { return }
    quarantineTimeoutTask?.cancel()
    ticket = nil
    let until = reservedUntil
    owned?.pendingUntil = until
    quarantineTimeoutTask = Task { @MainActor [weak self] in
      try? await Task.sleep(until: until, clock: .continuous)
      guard !Task.isCancelled, let self, reserved == command.id else { return }
      endReservation()
    }
    wake(.ready)
  }

  /// Ends only a reservation that outlived its ticket.
  private func endReservation() {
    guard ticket == nil, let id = reserved else { return }
    reserved = nil
    speakers?.finish(id)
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
    quarantineTimeoutTask?.cancel()
    quarantineTimeoutTask = nil
    ticket = nil
    if command.entering, command.origin == nil, owned == nil {
      standbyTarget = nil
      standbyDeadline = nil
    }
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
    if let link { link.allowRecording(otherUsers(link.target.input)) }
    let fenceInput = activeWorkerFenceInput
    let mayEnter =
      claim.offers.contains(target.uid) && enrolled.contains(target.uid)
      && canOffer(claim.permission) && !meeting
      && owned == nil && ticket == nil && fenceInput == nil && closingInput == nil
      && !otherUsers(input, except: claim.id) && deadline - .now >= .milliseconds(1750)
    if !mayEnter && ticket?.input != input && closingInput != input && fenceInput != input {
      return .ready
    }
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
          let command = Ticket(input: input, entering: true, origin: id, uid: target.uid)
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
    quarantineTimeoutTask?.cancel()
    let epoch = formatEpoch
    let maxHold = reservationMaxHold
    reservedUntil = .now + maxHold
    quarantineTimeoutTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: maxHold)
      guard !Task.isCancelled, let self, self.formatEpoch == epoch, self.ticket === command else {
        return
      }
      self.log("format reservation expired")
      self.resetSessionState(keepWorkerFenceFor: self.workerInFlightInput)
    }
    return true
  }

  private func enter(
    _ command: Ticket, _ permission: RevocableStartPermission, _ target: Target,
    _ cutoff: ContinuousClock.Instant, claim: Claim?
  ) async {
    guard let hardware, ticket === command else { return }
    let epoch = formatEpoch
    let background = claim == nil
    let notify: @Sendable () -> Void = { [weak self] in
      Task { @MainActor in self?.changed() }
    }
    let waitForQuiet = quietOnly.contains(target.uid)
    let (interval, miss) = await onQueue { () -> (Interval?, FastBluetoothTally.Start?) in
      guard let first = hardware.sample(target.input), first.pair.inputUID == target.uid
      else { return (nil, .unreadable) }
      guard .now < cutoff, !permission.isRevoked else { return (nil, nil) }
      if background, first.pair.high, first.pair.activity == .idle {
        guard case .renewed(let observer) = Self.resume(first.pair, hardware, notify) else {
          return (nil, .unreadable)
        }
        return (Interval(baseline: first.pair, observer: observer), nil)
      }
      let playing = first.clients.playing
      guard !waitForQuiet || !playing else { return (nil, .waitForQuiet) }
      guard first.pair.eligible, let observer = hardware.observe(first, notify) else {
        return (nil, first.pair.activity == .foreign ? .micInUse : .notEligible)
      }
      return (Interval(baseline: first.pair, observer: observer, playing: playing), nil)
    }
    guard epoch == formatEpoch else {
      interval?.observer.stop()
      return
    }
    if let miss {
      note(target.uid) { $0.start = miss }
      log("no entry: \(miss.rawValue)")
    }
    if let interval, interval.baseline.mode == .call {
      // #5416. The headset is already in the better call mode and nobody uses its mic.
      // This happens after an interrupted interval. There is nothing to write.
      guard .now < cutoff, ticket === command, !quitting, !meeting else {
        interval.observer.stop()
        finish(command, .ready)
        return
      }
      owned = interval
      speakers?.manage(interval.baseline.outputUID)
      log("entry adopted")
      finish(command, .ready)
      considerReturn()
      return
    }
    guard let interval, .now < cutoff, reserve(interval.baseline, command: command) else {
      interval?.observer.stop()
      finish(command, .ready)
      return
    }
    workerInFlightInput = interval.baseline.input
    let result = await issue(command, interval, hardware, permission, cutoff)
    if workerInFlightInput == interval.baseline.input { workerInFlightInput = nil }
    guard epoch == formatEpoch, ticket === command else {
      interval.observer.stop()
      clearWorkerFence(matching: interval.baseline.input)
      return
    }
    noteEntry(result, interval)
    switch result {
    case .settled, .released:
      guard command.ownsEntry else {
        interval.observer.stop()
        finish(command, .ready)
        return
      }
      let proven: Snapshot? = if case .settled(let live) = result { live } else { nil }
      let landed = if case .released(landed: false) = result { false } else { true }
      owned = interval
      owned?.unproven = proven == nil
      if landed { speakers?.manage(interval.baseline.outputUID) }
      if let proven {
        log(proven.high ? "entry confirmed" : "entry degraded")
      } else {
        log(landed ? "entry unproven" : "entry pending")
      }
      #if DEBUG
        if claim?.trial == true, landed, proven?.high != false, let id = command.origin,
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
      if landed { finish(command, .ready) } else { releasePending(command) }
      considerReturn()
    case .bypassed, .refused:
      if claim == nil, case .refused = result { nextPreparation = .now + .seconds(60) }
      interval.observer.stop()
      finish(command, .ready)
    case .unknown(let accepted):
      // A failed setter and a coincident external switch confer no ownership,
      // even when the later device readings look exactly like our target.
      if !accepted {
        if claim == nil { nextPreparation = .now + .seconds(60) }
        command.disown()
      }
      quarantine(command, interval)
    }
  }

  /// Facts of two headsets never mix in one usage row.
  private func note(_ headset: String, _ change: (inout FastBluetoothTally) -> Void) {
    if tally.headset != headset { tally = .init(headset: headset) }
    change(&tally)
  }

  private func noteEntry(_ result: Result, _ interval: Interval) {
    let headset = interval.baseline.inputUID
    switch result {
    case .settled(let live):
      note(headset) { $0.switches += 1 }
      noteLanding(live, interval)
    case .unknown(let accepted):
      note(headset) {
        if accepted { $0.switches += 1 }
        $0.start = .unsettled
      }
    case .released:
      note(headset) {
        $0.switches += 1
        $0.start = .unsettled
      }
    case .refused: note(headset) { $0.start = .refused }
    case .bypassed: break
    }
  }

  private func noteLanding(_ live: Snapshot, _ interval: Interval) {
    guard !live.high else { return }
    note(live.inputUID) { $0.start = .lowRate }
    if interval.playing { quietOnly.insert(live.inputUID) }
  }

  private enum Renewal: Sendable {
    case renewed(any BluetoothFormatObservation)
    case unsettled, lost
  }

  /// Start a new observer on a headset that is already in call mode. It reads every
  /// client again, before and after it subscribes to them.
  private nonisolated static func resume(
    _ origin: Snapshot, _ hardware: Hardware, pending: Bool = false,
    _ changed: @escaping @Sendable () -> Void
  ) -> Renewal {
    guard let first = hardware.sample(origin.input) else {
      // The headset went into its case. It comes back with the same number, so an old
      // interval would block the new connection until its last attempt, about a minute.
      return hardware.gone(origin.input) ? .lost : .unsettled
    }
    guard samePair(origin, first.pair) else { return .lost }
    guard first.pair.resumable else {
      return pending && first.pair.mode == .music ? .unsettled : .lost
    }
    guard let observer = hardware.observe(first, changed) else { return .unsettled }
    guard let live = hardware.read(origin.input), samePair(origin, live), live.resumable,
      !observer.invalidated
    else {
      observer.stop()
      return .unsettled
    }
    return .renewed(observer)
  }

  /// #5416. Any app that opens, closes or restarts sound can send a notice this observer
  /// cannot explain. That says nothing about the headset, so look at the headset itself.
  /// Another client on its mic, a changed route or music mode still ends the interval.
  private func renew(_ interval: Interval) {
    guard !quitting else {
      endStandby()
      forgetInterval()
      return
    }
    guard !renewing, settling == nil, let hardware else { return }
    renewing = true
    renewID &+= 1
    let currentRenew = renewID
    let epoch = formatEpoch
    let notify: @Sendable () -> Void = { [weak self] in
      Task { @MainActor in self?.changed() }
    }
    Task {
      let pending = interval.pendingUntil.map { .now < $0 } ?? false
      let result = await onQueue {
        Self.resume(interval.baseline, hardware, pending: pending, notify)
      }
      guard epoch == formatEpoch, renewID == currentRenew else {
        if case .renewed(let observer) = result { observer.stop() }
        return
      }
      renewing = false
      guard owned?.observer === interval.observer else {
        if case .renewed(let observer) = result { observer.stop() }
        considerReturn()
        return
      }
      switch result {
      case .renewed(let observer):
        // The new observer does not know what the old one already heard.
        if interval.observer.voiceChanged { endStandby() }
        interval.observer.stop()
        owned?.observer = observer
        owned?.unproven = false
        owned?.pendingUntil = nil
        if reserved != nil, ticket == nil {
          // The late change arrived. Guard the volume before anything can write to it.
          speakers?.manage(interval.baseline.outputUID)
          endReservation()
        }
        link?.adopt(observer)
        log("observation renewed")
        if link != nil { verifyLink() }
        considerReturn()
      case .unsettled:
        settleSoon()
      case .lost:
        endStandby()
        if interval.unproven {
          forgetInterval()
          log("entry not kept")
        } else {
          loseReturn()
        }
      }
    }
  }

  /// No clear answer yet. Look again soon and keep an open connection open meanwhile.
  /// Without a connection, stop after about a minute: the headset is most likely gone.
  private func settleSoon() {
    guard settling == nil, owned != nil, !quitting else { return }
    guard link != nil || settleAttempts < 35 else {
      loseReturn()
      return
    }
    let delay = min(2_000, 50 << min(settleAttempts, 6))
    // Our own long dictation says nothing about the headset, so it uses up no attempts.
    if settleAttempts < 6 || !(owned.map { otherUsers($0.baseline.input) } ?? false) {
      settleAttempts += 1
    }
    settling = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(delay))
      guard !Task.isCancelled, let self else { return }
      settling = nil
      if link != nil { verifyLink() }
      considerReturn()
    }
  }

  private func loseReturn() {
    if let owned { note(owned.baseline.inputUID) { $0.giveBack = .lost } }
    forgetInterval()
    log("return authority lost")
  }

  /// A new prepare replaces a pending return. Confirmed local users defer it.
  /// Another client on the mic or a changed route permanently revokes the inverse.
  private func considerReturn() {
    guard let interval = owned, ticket == nil else {
      takeOverConnection()
      return
    }
    let watch = interval.observer
    if interval.unproven || watch.invalidated || watch.profileEvents != 1 {
      renew(interval)
      return
    }
    let input = interval.baseline.input
    guard !quitting, !meeting, !watch.pendingActivity,
      !otherUsers(input), speakerIntents.isEmpty, let hardware, link == nil
    else { return }
    if startLinkIfRequested(interval, hardware) { return }
    let command = Ticket(input: input, entering: false)
    ticket = command
    guard reserve(interval.baseline, command: command) else {
      ticket = nil
      return
    }
    let revision = observationRevision
    let epoch = formatEpoch
    Task {
      workerInFlightInput = interval.baseline.input
      let result = await issue(command, interval, hardware, nil, .now + .seconds(1))
      if workerInFlightInput == interval.baseline.input { workerInFlightInput = nil }
      guard epoch == formatEpoch, ticket === command else {
        clearWorkerFence(matching: interval.baseline.input)
        return
      }
      switch result {
      case .settled(let restored):
        log(
          restored.inputHz == 24_000 || restored.kind == .ordinary
            ? "return confirmed" : "music restored, input rate changed")
        note(restored.inputUID) { $0.giveBack = .restored }
        forgetInterval()
        finish(command, .ready)
      case .refused:
        log("return refused")
        note(interval.baseline.inputUID) { $0.giveBack = .refused }
        forgetInterval()
        finish(command, .ready)
      case .bypassed:
        // No write. Pending own I/O or a membership scan wakes us on change.
        finish(command, .ready)
        if revision != observationRevision || interval.observer.invalidated {
          considerReturn()
        } else {
          settleSoon()
        }
      case .released:
        log("return left to macOS")
        forgetInterval()
        finish(command, .ready)
      case .unknown:
        quarantine(command, interval)
      }
    }
  }

  /// #5416. macOS opened this call connection for our own dictation, so it is ours only after
  /// that microphone closed and nobody else uses it. An ordinary headset always gets its
  /// connection here. A two-way headset gets it here when the press came before the early one,
  /// or the next press would have to wait for a new wireless connection.
  private func takeOverConnection() {
    guard let target = justClosed, takeOver == nil, canTakeOver(target), let hardware else {
      return
    }
    justClosed = nil
    let id = UUID()
    takeOver = id
    let epoch = formatEpoch
    let notify: @Sendable () -> Void = { [weak self] in
      Task { @MainActor in self?.changed() }
    }
    Task {
      var found: Interval?
      // Our microphone can still show for a moment after it closed. Look again until macOS
      // itself brings the music back.
      for attempt in 0..<20 {
        if attempt > 0 { try? await Task.sleep(for: .milliseconds(50)) }
        guard epoch == formatEpoch, takeOver == id, canTakeOver(target) else { break }
        let (interval, again) = await onQueue { () -> (Interval?, Bool) in
          guard let first = hardware.sample(target.input) else { return (nil, true) }
          guard first.pair.inputUID == target.uid else { return (nil, false) }
          if first.pair.activity == .own { return (nil, true) }
          switch Self.resume(first.pair, hardware, notify) {
          case .renewed(let observer):
            return (Interval(baseline: first.pair, observer: observer, afterTake: true), false)
          case .unsettled: return (nil, true)
          case .lost: return (nil, false)
          }
        }
        guard epoch == formatEpoch else {
          interval?.observer.stop()
          return
        }
        found = interval
        if !again { break }
      }
      if let found {
        if epoch == formatEpoch, takeOver == id, canTakeOver(target) {
          owned = found
          // The volume rules for two-way controls do not apply to an ordinary headset. The
          // other-audio hold keeps its usual way there.
          if found.baseline.kind == .twoWay { speakers?.manage(found.baseline.outputUID) }
          log("connection taken over")
        } else {
          found.observer.stop()
        }
      }
      guard epoch == formatEpoch, takeOver == id else { return }
      takeOver = nil
      considerReturn()
    }
  }

  private func canTakeOver(_ target: Target) -> Bool {
    owned == nil && ticket == nil && !quitting && !meeting && speakerIntents.isEmpty
      && !otherUsers(target.input) && enrolled.contains(target.uid)
      && fastTarget?.uid == target.uid && fastTarget?.input == target.input
  }

  private enum Result: Sendable {
    case settled(Snapshot)
    case bypassed, refused
    /// The way in: the press can record, but the change has no exclusive proof yet.
    /// The way back: macOS opened this connection and closes it itself. We wrote nothing.
    case released(landed: Bool)
    case unknown(accepted: Bool)
  }

  private func issue(
    _ command: Ticket, _ interval: Interval, _ hardware: Hardware,
    _ permission: RevocableStartPermission?, _ deadline: ContinuousClock.Instant
  ) async -> Result {
    await onQueue {
      let watch = interval.observer
      let initial = interval.baseline
      let entering = command.entering
      guard let pair = hardware.read(initial.input) else { return .bypassed }
      guard Self.samePair(initial, pair) else { return entering ? .bypassed : .refused }
      if !entering && (pair.activity == .foreign || pair.mode != .call) { return .refused }
      let ordinary = initial.kind == .ordinary
      // Without a listed music rate there is no safe command. macOS brings the music back.
      if ordinary && (entering || pair.musicHz == nil) { return .refused }
      if !entering, !ordinary, initial.mode == .call, !initial.high, !pair.high {
        return .released(landed: true)
      }
      guard pair.activity == .idle, !entering || pair == initial,
        command.commit(watch, before: deadline, permission: permission)
      else { return .bypassed }

      // Only this worker touches the format property. A successful setter alone
      // cannot authorize capture, another command, or the next speaker write.
      #if DEBUG
        AudioCaptureManager.btRouteLog(
          entering ? "Bluetooth format: requesting entry" : "Bluetooth format: requesting return")
      #endif
      let status =
        if ordinary, let musicHz = pair.musicHz {
          hardware.restore(initial.output, musicHz)
        } else {
          hardware.request(initial.output, entering)
        }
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
      // A headset can pass through the lower quality on its way to 48 kHz. A press does not
      // wait for that. A preparation has nobody waiting.
      let patience = until - .milliseconds(entering && command.origin == nil ? 500 : 1_000)
      var prior: Snapshot?
      repeat {
        if entering {
          // The proof gives the right to send the headset back. A recording does not need
          // that right, so an unclear observer does not hold it. Two equal readings do.
          if let sample = hardware.read(initial.input), Self.samePair(initial, sample),
            sample.mode == .call
          {
            if sample == prior {
              if sample.high || .now >= patience, sample.activity == .idle,
                !watch.pendingActivity, watch.confirmChange(profileEvents: goal)
              {
                return .settled(sample)
              }
              if sample.high { return .released(landed: true) }
            }
            prior = sample
          } else {
            prior = nil
          }
          Thread.sleep(forTimeInterval: 0.01)
          continue
        }
        guard !watch.invalidated, watch.profileEvents <= goal else {
          return .unknown(accepted: true)
        }
        if !watch.pendingActivity, watch.profileEvents == goal,
          let sample = hardware.read(initial.input), Self.samePair(initial, sample),
          !watch.invalidated, !watch.pendingActivity, watch.profileEvents == goal
        {
          guard sample.activity == .idle, sample.mode == .music else {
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
      return entering ? .released(landed: false) : .unknown(accepted: true)
    }
  }

  private nonisolated static func samePair(_ a: Snapshot, _ b: Snapshot) -> Bool {
    a.input == b.input && a.output == b.output && a.inputUID == b.inputUID
      && a.outputUID == b.outputUID
  }

  private func quarantine(_ command: Ticket, _ interval: Interval) {
    // An accepted write can take effect after its caller times out. Do not infer ownership
    // from its target rate. Bound quarantine so an unanswered transition cannot wedge
    // subsequent dictations indefinitely.
    uncertain = interval
    log("unsettled")
    changed()
    guard ticket === command, uncertain != nil else { return }
    let epoch = formatEpoch
    let timeout = lateReturn
    quarantineTimeoutTask?.cancel()
    quarantineTimeoutTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: timeout)
      guard !Task.isCancelled, let self, self.formatEpoch == epoch, self.ticket === command else {
        return
      }
      if !command.entering {
        self.note(interval.baseline.inputUID) { $0.giveBack = .lost }
      }
      self.log(interval.baseline.kind == .ordinary ? "return given up" : "quarantine given up")
      self.resetSessionState()
    }
  }

  private func changed() {
    observationRevision &+= 1
    if link != nil { verifyLink() }
    guard let interval = uncertain, let command = ticket, let hardware else {
      considerReturn()
      return
    }
    guard !checkingUncertain else { return }
    checkingUncertain = true
    let revision = observationRevision
    let epoch = formatEpoch
    Task {
      let settled = await onQueue { () -> Snapshot? in
        let watch = interval.observer
        let id = interval.baseline.input
        // A lost first read is not a lost callback. Resolve only the bind
        // fence from two subsequent target readings, never the inverse right.
        guard watch.sawProfileNotice, !watch.pendingActivity,
          let a = hardware.read(id), Self.samePair(a, interval.baseline)
        else { return nil }
        Thread.sleep(forTimeInterval: 0.02)
        guard let b = hardware.read(id), a == b, !watch.pendingActivity,
          b.activity == .idle, b.mode == (command.entering ? .call : .music)
        else { return nil }
        return b
      }
      guard epoch == formatEpoch else { return }
      checkingUncertain = false
      guard ticket === command else { return }
      guard revision == observationRevision else {
        changed()
        return
      }
      guard let settled else { return }
      uncertain = nil
      if command.entering {
        noteLanding(settled, interval)
      } else {
        note(settled.inputUID) { $0.giveBack = .restored }
      }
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

// MARK: - Opt-in, disabled-stream standby

extension BluetoothFormatSession {
  /// Called for a confirmed, selected headset. Recent activity can initiate a
  /// new interval. Older activity can only keep an existing interval alive.
  package func updateStandby(for device: AudioInputDevice?, mayStart: Bool) {
    guard let device, !device.uid.isEmpty, device.id != kAudioObjectUnknown,
      hardware != nil, openLink != nil, !quitting, !meeting, !standbyBlocked,
      enrolled.contains(device.uid)
    else {
      fastTarget = nil
      endStandby()
      return
    }
    let target = Target(input: device.id, uid: device.uid, followsDefault: true)
    if fastTarget == nil { log("headset can be prepared") }
    fastTarget = target
    if let prior = standbyTarget, prior.uid != device.uid || prior.input != device.id {
      endStandby()
    }
    if link != nil {
      verifyLink()
      return
    }
    // An ordinary headset gets its connection only from the end of a dictation.
    guard !ordinary.contains(device.uid) else { return }
    guard mayStart else {
      // Never reuse an old intent after an intervening press or a failed start.
      endStandby()
      return
    }
    guard ticket == nil, activeWorkerFenceInput == nil, claims.isEmpty, speakerIntents.isEmpty,
      .now >= nextPreparation
    else { return }
    #if DEBUG
      guard !debugArmed, !otherTrialActive else { return }
    #endif
    arm(target)
    if owned != nil {
      considerReturn()
      return
    }

    // This is a profile opportunity only. It is never given to HAL prepare,
    // the microphone manager, or the recording pipeline.
    let permission = RevocableStartPermission()
    let command = Ticket(input: device.id, entering: true, uid: device.uid)
    ticket = command
    let cutoff = ContinuousClock.now + .milliseconds(750)
    Task { [weak self] in
      try? await Task.sleep(until: cutoff, clock: .continuous)
      guard let self, ticket === command else { return }
      withdrawProposed()
    }
    Task {
      await enter(command, permission, target, cutoff, claim: nil)
    }
  }

  private func arm(_ target: Target) {
    standbyTarget = target
    // A preparation is short-lived even if a submitted command settles
    // late. Keep its fence, but never reuse its intent after a real press.
    let deadline = ContinuousClock.now + .seconds(2)
    standbyDeadline = deadline
    Task { [weak self] in
      try? await Task.sleep(until: deadline, clock: .continuous)
      guard let self, standbyDeadline == deadline else { return }
      delayPreparation()
      endStandby()
      considerReturn()
    }
  }

  /// One failure can be bad luck. Do not switch the music back and forth after a second one.
  private func delayPreparation() {
    nextPreparation = .now + .seconds(preparationFailed ? 60 : 10)
    preparationFailed = true
  }

  package func waitForStandbyStop(until deadline: ContinuousClock.Instant) {
    guard let link else { return }
    if !link.waitForClose(until: deadline) { log("standby release unverified") }
  }

  private func startLinkIfRequested(_ interval: Interval, _ hardware: Hardware) -> Bool {
    guard interval.mayLink else { return false }
    if standbyTarget == nil, let fastTarget, openLink != nil, !standbyBlocked,
      // Holding what a dictation just used never interrupts the music, so an earlier failed
      // preparation does not delay it.
      interval.afterTake || .now >= nextPreparation,
      fastTarget.uid == interval.baseline.inputUID,
      fastTarget.input == interval.baseline.input
    {
      #if DEBUG
        guard !debugArmed, !otherTrialActive else { return false }
      #endif
      // A press just ended and Fast Bluetooth is still on. Going back to music now
      // would make the next press wait for a new wireless connection.
      arm(fastTarget)
      owned?.afterTake = false
    }
    guard let standbyTarget, let standbyDeadline, .now < standbyDeadline,
      let openLink, !standbyBlocked,
      standbyTarget.uid == interval.baseline.inputUID,
      standbyTarget.input == interval.baseline.input
    else { return false }
    let candidate = FastBluetoothLink(
      pair: interval.baseline, observer: interval.observer, queue: queue, deadline: standbyDeadline)
    link = candidate
    checkingLink = true
    recheckLink = false
    log("preparing standby")
    candidate.start(open: openLink, read: hardware.sample) { [weak self] status in
      self?.checked(candidate, status)
    }
    return true
  }

  private func verifyLink() {
    guard let link, !link.stopping, let hardware else { return }
    // A real take can retire during a check that allowed active input.
    // Always consume that change with fresh evidence before reporting ready.
    if checkingLink {
      recheckLink = true
      return
    }
    guard !link.observer.pendingActivity else { return }
    checkingLink = true
    recheckLink = false
    link.check(read: hardware.sample) { [weak self] status in
      self?.checked(link, status)
    }
  }

  private func checked(_ candidate: FastBluetoothLink, _ result: FastBluetoothLink.Status) {
    guard link === candidate, !candidate.stopping else { return }
    checkingLink = false
    switch result {
    case .ready:
      if recheckLink || candidate.observer.pendingActivity {
        verifyLink()
        return
      }
      if settling == nil, !candidate.observer.invalidated { settleAttempts = 0 }
      if !standbyReady {
        if candidate.observer.invalidated {
          considerReturn()
          return
        }
        guard candidate.confirmPrepared() else {
          delayPreparation()
          endStandby()
          return
        }
        preparationFailed = false
        standbyDeadline = nil
        standbyReady = true
        note(candidate.target.inputUID) { $0.start = .ready }
        log(
          candidate.target.kind == .ordinary || candidate.high
            ? "standby prepared" : "standby prepared at call sound")
      }
      let shown = candidate.target.kind == .ordinary || candidate.high
      if shown != shownReady {
        shownReady = shown
        onStandbyChanged?(shown)
      }
    case .unsettled:
      settleSoon()
    case .playing, .dropped:
      // Not a failure, so the next dictation does not wait for a new try.
      note(candidate.target.inputUID) { $0.start = result == .playing ? .playing : .dropped }
      log(result == .playing ? "standby yields to playback" : "headset closed its connection")
      // Our own switch gave the lower sound. The next try must not interrupt the music again.
      if result == .playing, candidate.target.kind == .twoWay, candidate.target.mode == .music {
        quietOnly.insert(candidate.target.inputUID)
      }
      // Only the next dictation can hold the connection again. Now the music comes back.
      owned?.mayLink = false
      endStandby()
    case .lost, .unsafe, .unavailable:
      // A partial start never entitles us to reset a device we no longer own.
      delayPreparation()
      if result == .unsafe { standbyBlocked = true }
      note(candidate.target.inputUID) {
        guard $0.start != .lowRate else { return }
        $0.start = result == .unsafe ? .linkUnsafe : result == .lost ? .linkLost : .linkUnavailable
      }
      log("standby unavailable")
      endStandby()
    }
  }

  private func endStandby() {
    standbyTarget = nil
    standbyDeadline = nil
    // Only a later dictation can open another connection on an ordinary headset.
    if owned?.baseline.kind == .ordinary { owned?.mayLink = false }
    if let ticket, ticket.entering, ticket.origin == nil { withdrawProposed() }
    guard let candidate = link, !candidate.stopping else { return }
    standbyReady = false
    shownReady = false
    onStandbyChanged?(false)
    candidate.stop { [weak self] safe in
      guard let self, link === candidate else { return }
      checkingLink = false
      link = nil
      if ticket == nil && activeWorkerFenceInput == nil { wake(.ready) }
      if safe {
        log("standby closed")
        if candidate.lost {
          if let owned { note(owned.baseline.inputUID) { $0.giveBack = .lost } }
          forgetInterval()
        } else {
          considerReturn()
        }
      } else {
        standbyBlocked = true
        forgetInterval()
        log("standby release unverified")
      }
    }
  }
}
