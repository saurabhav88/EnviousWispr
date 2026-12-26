import CoreAudio
import EnviousWisprAudio
import EnviousWisprCore
import Foundation

// #1413 — what happens to OTHER audio between recording start and recording end.
//
// Shape mirrors `RecordingSoundCue`: state-gated on entry to `.recording`, released
// on the FIRST published transition away, per backend, so every ending the
// coordinator sees (normal stop, cancel, stall, dead mic, advisory) lands here
// identically. The two endings the coordinator never sees — process death and a
// Cocoa quit — are covered by the on-disk record (`OtherAudioHoldStore`) plus
// `adoptOrphans()` at launch and `finishForTermination()` at quit.
//
// Disposition and retirement rules are the plan's §4 tables (P1-P12, M1-M4,
// R1-R6); the enum cases here ARE that vocabulary. No sentence in this file
// invents a disposition outside it.

/// The take-level facts the telemetry sink receives once, when the hold's
/// restore has run. Every field is shape, never content; a timing whose
/// operation did not execute is nil and stays absent on the wire.
struct OtherAudioTakeSummary: Equatable, Sendable {
  var mode: String
  var volume: OtherAudioPropertyDisposition
  var mute: OtherAudioPropertyDisposition
  var media: OtherAudioMediaDisposition
  var outputTransport: String?
  var applyMicros: Int?
  var restoreMicros: Int?
  var recordMicros: Int?
  /// Closed operation/reason for a failure that is a CONDITION, not our defect
  /// (`record_failed`, `unsupported_output`, `consent_needed`, ...). nil when none.
  var failure: String?
  /// v1.1: which media route answered (`adapter` / `scripted` / `none`) and the
  /// adapter's bounded failure class when it was tried and failed. nil until
  /// the pause outcome arrives (a late outcome carries them on the settlement).
  var mediaRoute: String? = nil
  var adapterFailure: String? = nil
  /// Local correlation only, so a late media settlement reaches ITS take's row.
  /// Never included in vendor properties.
  var holdID: UUID = UUID()
  /// #4971: exact kernel take id from `.recording` entry; never guessed via newest row.
  var takeID: String? = nil
}

/// Where the hold reports. The live sink folds the summary onto the take's
/// existing `dictation.terminal` row and writes breadcrumbs; `captureDefect` is
/// reserved for established app defects (plan §3.7).
@MainActor
protocol OtherAudioTelemetrySink: AnyObject {
  func recordKnownFacts(_ summary: OtherAudioTakeSummary)
  func recordTakeSummary(_ summary: OtherAudioTakeSummary)
  /// Called once the media half of the same hold settles, possibly after the
  /// summary; the sink updates only the row that hold's summary landed on.
  func recordMediaSettled(
    _ media: OtherAudioMediaDisposition, holdID: UUID, failure: String?, route: String?,
    adapterFailure: String?)
  func breadcrumb(_ message: String, data: [String: String])
  func captureDefect(_ message: String, data: [String: String])
}

@MainActor
final class OtherAudioHold {
  /// Injected so tests run against fakes and a controllable clock; production
  /// values come from `WisprBootstrapper`.
  struct Dependencies {
    var effects: OtherAudioEffects
    /// The current default OUTPUT device id; production reads
    /// `AudioDeviceEnumerator.defaultOutputDeviceID`, the existing authority.
    var defaultOutputDeviceID: () -> AudioDeviceID?
    var store: OtherAudioHoldStore
    var telemetry: any OtherAudioTelemetrySink
    var log: @MainActor (String) -> Void
    /// Monotonic microseconds.
    var nowMicros: () -> Int
    var sleep: @Sendable (TimeInterval) async throws -> Void
    var pid: Int32
    /// True only for a live process that IS an EnviousWispr build. A bare
    /// liveness probe is not enough: a pid recorded before a crash can be
    /// reused by an unrelated long-lived process before the next launch, and
    /// the record would then be left alone with the Mac still lowered or muted
    /// (cloud review, PR #3000). The live closure checks the executable's name.
    var isProcessAlive: @Sendable (Int32) -> Bool
    /// #3972 R10: true while an EnviousMeet meeting is starting, recording or stopping. A
    /// dictation then never turns down, mutes or pauses what the Mac plays, because that sound
    /// is the meeting's call track.
    var isMeetingCapturing: @MainActor () -> Bool = { false }
    var cues: RecordingCueActivity = RecordingSoundCuePlayer.shared.activity
    /// Monotonic sleep helper used for bounded quit waits (overridden in deterministic tests).
    var quitSleep: @Sendable (ContinuousClock.Instant) async throws -> Void = {
      try await ContinuousClock().sleep(until: $0)
    }
  }

  /// Half the slider, not a fifth: the macOS output slider is far from linear to
  /// the ear, and x0.2 read as muted on the built-in speakers (founder, live
  /// test 2026-09-15). Half still clearly "turns down" while staying audible.
  static let turnDownFactor: Float = 0.5
  static let volumeTolerance: Float = 0.01

  private let deps: Dependencies

  private struct Live {
    var record: OtherAudioHoldRecord
    var backend: ASRBackendType
    var transport: String
    var takeID: String?
    var applyTask: Task<Void, Never>?
    var applied = false
    var applyMicros: Int?
    var recordMicros: Int?
    /// A media condition that settled during the take (`consent_needed`, ...).
    var failure: String?
    var mediaRoute: String?
    var adapterFailure: String?
  }

  private struct ActiveRestore {
    let record: OtherAudioHoldRecord
    var id: UUID { record.id }
    let phase: OutputRestorePhase
    let startedAtMicros: Int
    let mode: String
    let transport: String?
    let applyMicros: Int?
    let recordMicros: Int?
    let media: OtherAudioMediaDisposition
    let failure: String?
    let mediaRoute: String?
    let adapterFailure: String?
    let takeID: String?
  }

  private struct DeferredBegin {
    let backend: ASRBackendType
    let mode: OtherAudioWhileDictating
    let startDelay: TimeInterval
    let startCueSettled: (@Sendable () async -> Void)?
    let takeID: String?
    var reconciled = false
  }

  private struct FormatReservation {
    let id: UUID
    let outputUID: String
    let revoke: @Sendable () -> Bool
    var queuedCues: [RecordingCueActivity.Submission] = []
  }

  @MainActor private final class QuitWaiterBox {
    var fired = false
  }

  var formatReservationMaxHold: Duration = .seconds(4)
  private var formatReservationTimeoutTask: Task<Void, Never>?
  private var reservation: FormatReservation?
  private var managedOutput: String?
  private var pendingRecovery: [UUID: OtherAudioHoldRecord] = [:]
  private var preparing: (id: UUID, request: DeferredBegin, task: Task<Void, Never>)?
  private var adoptAfterChange = false
  private var waitingForSpeaker = false
  var onFormatAvailabilityChanged: (@MainActor () -> Void)?

  private var live: Live?
  private var activeRestore: ActiveRestore?
  private var queuedOrphans: [OtherAudioHoldRecord] = []
  private var ownedOrphanIDs: Set<UUID> = []
  private var adoptionClaiming = false
  private var orphansPausedForMeeting = false
  private var pumpingOrphans = false
  private var unconfirmedSpeakerChangeHeld = false
  private var needsOrphanRetry = false
  private var currentGateCancelled = false
  private var deferredBegin: DeferredBegin?
  private var gate: OutputRestoreCueGate?
  private var quitting = false
  private var quitDeadline: ContinuousClock.Instant?
  private var quitNow: (@MainActor () -> ContinuousClock.Instant)?
  private var quitWaiters: [@MainActor () -> Void] = []

  var outputRestoreGate: OutputRestoreCueGate? { gate }

  private var isHoldGateOpen: Bool {
    adoptionClaiming || activeRestore != nil || !queuedOrphans.isEmpty || gate != nil
  }

  private var isGateIdle: Bool {
    !adoptionClaiming && activeRestore == nil && queuedOrphans.isEmpty
      && mediaResumesPending.isEmpty && live == nil
  }

  init(dependencies: Dependencies) {
    self.deps = dependencies
  }

  // MARK: - Bluetooth profile changes (#5416)

  func setManagedOutput(_ uid: String?) {
    managedOutput = uid
  }

  /// A player command owns no property. Its late completion must neither hold
  /// up music mode nor drop a lease in the middle of a hardware change.
  private var speakersIdle: Bool {
    !isHoldGateOpen && preparing == nil && deferredBegin == nil
      && (live == nil || live?.record.mode == OtherAudioWhileDictating.pauseMusic.rawValue)
  }

  func reserveFormatChange(
    outputUID: String, id: UUID, revoke: @escaping @Sendable () -> Bool
  ) -> Bool {
    guard !outputUID.isEmpty, reservation == nil, !quitting, !deps.isMeetingCapturing(),
      !needsOrphanRetry, !adoptAfterChange, !unconfirmedSpeakerChangeHeld
    else { return false }
    guard speakersIdle else {
      waitingForSpeaker = true
      return false
    }
    guard pendingRecovery.isEmpty,
      case .acquired = deps.store.tryAcquireSpeakerLease()
    else { return false }
    guard
      deps.cues.reserve(
        outputUID: outputUID,
        whenIdle: { [weak self] in self?.onFormatAvailabilityChanged?() },
        intercept: { [weak self] cue in
          guard let self, self.reservation?.id == id else {
            cue.submit()
            return
          }
          self.reservation?.queuedCues.removeAll { !$0.pending }
          self.reservation?.queuedCues.append(cue)
          let cueID = cue.id
          guard let observer = self.deps.effects.volume as? any ManagedOutputObserving else {
            self.routeCue(cueID, reservationID: id, outputUID: nil)
            return
          }
          observer.readCueOutput { [weak self] uid in
            self?.routeCue(cueID, reservationID: id, outputUID: uid)
          }
        })
    else {
      releaseSpeakerLeaseIfIdleAndConfirmed()
      return false
    }
    waitingForSpeaker = false
    reservation = FormatReservation(id: id, outputUID: outputUID, revoke: revoke)
    formatReservationTimeoutTask?.cancel()
    let maxHold = formatReservationMaxHold
    formatReservationTimeoutTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: maxHold)
      guard !Task.isCancelled, let self, self.reservation?.id == id else { return }
      self.deps.log("format_reservation_expired")
      self.releaseReservation()
      self.releaseSpeakerLeaseIfIdleAndConfirmed()
      self.runDeferredBeginIfReady()
    }
    return true
  }

  private func routeCue(_ cueID: UUID, reservationID: UUID, outputUID: String?) {
    guard let current = reservation, current.id == reservationID,
      let cue = current.queuedCues.first(where: { $0.id == cueID })
    else { return }
    if quitting || deps.isMeetingCapturing() {
      cue.cancel()
    } else if let outputUID, !outputUID.isEmpty, outputUID != current.outputUID {
      // Keep the fallback queued until the worker claims a verified bind or
      // the reservation ends. Never redirect other cues on this route sample.
      cue.submit(boundTo: outputUID)
    } else if withdrawFormatChange() {
      releaseSpeakerLeaseIfIdleAndConfirmed()
    }
  }

  private func releaseReservation() {
    formatReservationTimeoutTask?.cancel()
    formatReservationTimeoutTask = nil
    let cues = reservation?.queuedCues ?? []
    reservation = nil
    deps.cues.release()
    for cue in cues {
      if quitting || deps.isMeetingCapturing() { cue.cancel() } else { cue.submit() }
    }
  }

  private func interruptFormatChange() {
    let cues = reservation?.queuedCues ?? []
    reservation?.queuedCues.removeAll()
    for cue in cues { cue.cancel() }
    if !withdrawFormatChange() {
      deps.cues.release()
    }
  }

  /// The ticket owner serializes this exact withdrawal with actual submission.
  /// A committed change keeps its lease until the owner's settlement callback.
  @discardableResult
  private func withdrawFormatChange() -> Bool {
    guard let reservation else { return true }
    guard reservation.revoke() else { return false }
    releaseReservation()
    return true
  }

  func finishFormatChange(id: UUID) {
    guard reservation?.id == id else { return }
    releaseReservation()
    if adoptAfterChange {
      adoptAfterChange = false
      adoptOrphans()
    } else {
      runDeferredBeginIfReady()
    }
    releaseSpeakerLeaseIfIdleAndConfirmed()
  }

  private func notifySpeakerAvailable() {
    guard waitingForSpeaker, speakersIdle, !quitting else { return }
    waitingForSpeaker = false
    // The coordinator submits the matching stop cue after handle() on this
    // same actor turn. Give that cue its place before the owner may retry.
    Task { @MainActor [weak self] in
      guard let self, !self.quitting else { return }
      self.onFormatAvailabilityChanged?()
    }
  }

  private func cancelPendingBegin() {
    deferredBegin = nil
    preparing?.task.cancel()
    preparing = nil
    releaseSpeakerLeaseIfIdleAndConfirmed()
  }

  // MARK: - EnviousMeet (#3972 R10, R28)

  private var mediaResumesPending: Set<UUID> = []
  private var mediaSettleWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

  /// Called when a meeting is about to open its sources: ends a dictation hold still open
  /// (restoring volume and mute off-main) and waits up to `timeout` for both hardware restore
  /// and any paused player's resume to settle. If `timeout` expires while a hardware lookup/read
  /// probe is still in `.reading`, transitions `.reading -> .abandoned`, pauses unstarted orphans
  /// on disk, cancels queued stale cues, keeps `outputRestoreGate` holding new dictation holds
  /// until the worker returns, and admits the meeting. Active `.writing`, `adoptionClaiming`,
  /// or pending media resumes return `false` (`.finishDictationFirst`).
  func meetingRecordingWillStart(timeout: Duration = .seconds(1)) async -> Bool {
    interruptFormatChange()
    cancelPendingBegin()
    if adoptAfterChange {
      adoptAfterChange = false
      needsOrphanRetry = true
    }
    if live != nil { end(reason: "meeting_recording") }
    if isGateIdle { return true }
    if !adoptionClaiming && mediaResumesPending.isEmpty,
      let current = activeRestore,
      current.phase.wasAbandoned
    {
      retainUnconfirmed(current.record)
      pauseUnstartedOrphansOnDisk()
      cancelQueuedCuesKeepingHoldGate()
      return true
    }
    guard !Task.isCancelled else { return false }
    let waiterID = UUID()
    let deadline = Task { @MainActor [weak self] in
      try? await Task.sleep(for: timeout)
      guard !Task.isCancelled else { return }
      self?.handleMeetingTimeout(waiterID: waiterID)
    }
    defer { deadline.cancel() }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        if Task.isCancelled || isGateIdle {
          continuation.resume(returning: isGateIdle && !Task.isCancelled)
        } else {
          mediaSettleWaiters[waiterID] = continuation
        }
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.releaseMediaSettleWaiter(waiterID, settled: false) }
    }
  }

  private func handleMeetingTimeout(waiterID: UUID) {
    guard let continuation = mediaSettleWaiters.removeValue(forKey: waiterID) else { return }
    if isGateIdle {
      continuation.resume(returning: true)
      return
    }
    if !adoptionClaiming && mediaResumesPending.isEmpty,
      let current = activeRestore,
      current.phase.abandonIfReading() || current.phase.wasAbandoned
    {
      retainUnconfirmed(current.record)
      pauseUnstartedOrphansOnDisk()
      cancelQueuedCuesKeepingHoldGate()
      continuation.resume(returning: true)
      return
    }
    continuation.resume(returning: false)
  }

  /// Resumes one waiter at most once: it is removed before it is resumed.
  private func releaseMediaSettleWaiter(_ id: UUID, settled: Bool) {
    mediaSettleWaiters.removeValue(forKey: id)?.resume(returning: settled)
  }

  private func releaseSettleWaitersIfIdle() {
    guard isGateIdle else { return }
    let waiters = mediaSettleWaiters
    mediaSettleWaiters.removeAll()
    for waiter in waiters.values { waiter.resume(returning: true) }
  }

  #if DEBUG
    var mediaSettleWaiterCountForTesting: Int { mediaSettleWaiters.count }
  #endif

  /// Read-only test seams kept available across Debug and Release test builds.
  var isGateOpenForTesting: Bool { isHoldGateOpen }
  var pendingApplyForTesting: Task<Void, Never>? { preparing?.task ?? live?.applyTask }

  // MARK: - Coordinator entry point

  /// Call on every `PipelineState` transition for one backend, BEFORE the sound
  /// cue's own `handle`.
  func handle(
    _ state: PipelineState, backend: ASRBackendType,
    mode: OtherAudioWhileDictating, startDelay: TimeInterval,
    startCueSettled: (@Sendable () async -> Void)? = nil,
    takeID: String? = nil
  ) {
    switch state {
    case .recording:
      guard !quitting else { return }
      guard live == nil else { return }
      if let pending = preparing?.request ?? deferredBegin {
        guard pending.backend != backend || pending.takeID != takeID else { return }
        cancelPendingBegin()
      }
      guard mode != .nothing else { return }
      guard !deps.isMeetingCapturing() else {
        deps.log("hold skipped mode=\(mode.rawValue) reason=meeting_recording")
        return
      }
      deferredBegin = DeferredBegin(
        backend: backend, mode: mode, startDelay: startDelay,
        startCueSettled: startCueSettled, takeID: takeID)
      runDeferredBeginIfReady()
    case .idle, .loadingModel, .transcribing, .polishing, .complete, .error, .advisory:
      if let pending = preparing?.request ?? deferredBegin, pending.backend == backend,
        takeID == nil || pending.takeID == nil || pending.takeID == takeID
      {
        cancelPendingBegin()
        notifySpeakerAvailable()
      }
      guard let current = live, current.backend == backend,
        takeID == nil || current.takeID == nil || current.takeID == takeID
      else { return }
      end(reason: "transition")
    }
  }

  // MARK: - Begin (P1, P2 at selection time)

  private func begin(_ request: DeferredBegin) {
    let mode = request.mode
    let backend = request.backend
    let takeID = request.takeID
    if mode == .pauseMusic, reservation != nil {
      beginMediaOnly(backend: backend, takeID: takeID)
      return
    }
    if mode == .turnDown || mode == .mute {
      switch deps.store.tryAcquireSpeakerLease() {
      case .acquired:
        break
      case .heldByOtherProcess:
        deps.log("hold skipped mode=\(mode.rawValue) reason=cross_process_owned")
        deps.telemetry.breadcrumb(
          "other_audio skipped", data: ["mode": mode.rawValue, "reason": "cross_process_owned"])
        deps.telemetry.recordTakeSummary(
          OtherAudioTakeSummary(
            mode: mode.rawValue, volume: .notApplied, mute: .notApplied, media: .nothingPaused,
            outputTransport: nil, failure: "cross_process_owned", takeID: takeID))
        return
      case .storeUnavailable:
        deps.log("hold skipped mode=\(mode.rawValue) reason=record_failed")
        deps.telemetry.breadcrumb(
          "other_audio record_failed", data: ["mode": mode.rawValue, "error": "lease_open_failed"])
        deps.telemetry.recordTakeSummary(
          OtherAudioTakeSummary(
            mode: mode.rawValue, volume: .notApplied, mute: .notApplied, media: .nothingPaused,
            outputTransport: nil, failure: "record_failed", takeID: takeID))
        return
      }
    }

    let volume = deps.effects.volume
    let device = deps.defaultOutputDeviceID().flatMap { volume.identity(of: $0) }
    if let reservation, device == nil || device?.uid == reservation.outputUID,
      !withdrawFormatChange()
    {
      deferredBegin = request
      return
    }
    // Pause music needs no output device (cloud review, PR #3000): a Mac with no
    // default output, or one mid-switch, still gets its player paused. The
    // volume modes cannot run without one.
    guard let device = device, mode != .pauseMusic else {
      if mode == .pauseMusic {
        beginMediaOnly(backend: backend, takeID: takeID)
        return
      }
      deps.log("hold skipped mode=\(mode.rawValue) reason=no_output_device")
      deps.telemetry.recordTakeSummary(
        OtherAudioTakeSummary(
          mode: mode.rawValue, volume: .notApplied, mute: .notApplied,
          media: .nothingPaused, outputTransport: nil, failure: "no_output_device", takeID: takeID)
      )
      releaseSpeakerLeaseIfIdleAndConfirmed()
      return
    }

    // Never apply a second reduction to an outstanding change. Reconcile
    // exactly that record once through the same guarded orphan transaction.
    if let record = pendingRecovery.values.first(where: { $0.original.deviceUID == device.uid }) {
      guard !request.reconciled else {
        deps.log("hold skipped mode=\(mode.rawValue) reason=unconfirmed_output")
        return
      }
      // A later non-meeting take may retry its own saved record even if
      // a previous meeting interrupted a read before it could settle.
      orphansPausedForMeeting = false
      deferredBegin = request
      deferredBegin?.reconciled = true
      queuedOrphans.append(record)
      pumpOrphans()
      return
    }
    guard device.uid == managedOutput else {
      begin(request, on: device, witness: nil)
      return
    }

    let id = UUID()
    let observer = volume as? any ManagedOutputObserving
    let task = Task { @MainActor [weak self] in
      guard !Task.isCancelled else { return }
      let witness = await observer?.observeSharedControls(of: device)
      guard let self, self.preparing?.id == id, !Task.isCancelled else { return }
      self.preparing = nil
      guard let witness, witness.device == device, witness.isCurrent(),
        self.managedOutput == device.uid, !self.quitting, !self.deps.isMeetingCapturing()
      else {
        self.deps.log("hold skipped mode=\(mode.rawValue) reason=unverified_output")
        self.releaseSpeakerLeaseIfIdleAndConfirmed()
        self.notifySpeakerAvailable()
        return
      }
      self.begin(request, on: device, witness: witness)
      self.notifySpeakerAvailable()
      await self.live?.applyTask?.value
    }
    preparing = (id, request, task)
  }

  private func begin(
    _ request: DeferredBegin, on device: OutputDeviceIdentity, witness: OutputControlWitness?
  ) {
    let mode = request.mode
    let backend = request.backend
    let takeID = request.takeID
    let startCueSettled = request.startCueSettled
    let startDelay = request.startDelay
    let volume = deps.effects.volume
    let volumeRead = volume.readVolume(of: device.id)
    let muteRead = volume.readMute(of: device.id)
    let transport =
      AudioDeviceEnumerator.transportLabel(forTransportType: device.transportTypeRaw) ?? "other"
    // A read FAILURE is not "unsupported": the volume-zero fallback is authorised
    // only for a device with no mute control, never for one we could not read.
    let requiredReadFailed: Bool
    switch mode {
    case .turnDown: requiredReadFailed = volumeRead == .unreadable
    case .mute:
      requiredReadFailed =
        muteRead == .unreadable || (muteRead == .unsupported && volumeRead == .unreadable)
    case .nothing, .pauseMusic: requiredReadFailed = false
    }
    if requiredReadFailed || witness?.isCurrent() == false {
      deps.log("hold skipped mode=\(mode.rawValue) device=\(device.uid) reason=output_read_failed")
      deps.telemetry.breadcrumb(
        "other_audio skipped", data: ["mode": mode.rawValue, "reason": "output_read_failed"])
      deps.telemetry.recordTakeSummary(
        OtherAudioTakeSummary(
          mode: mode.rawValue, volume: .notApplied, mute: .notApplied, media: .nothingPaused,
          outputTransport: transport, failure: "output_read_failed", takeID: takeID))
      releaseSpeakerLeaseIfIdleAndConfirmed()
      return
    }
    var original = OutputVolumeSnapshot(
      deviceUID: device.uid, layout: witness == nil ? nil : .shared)
    if case .value(let v) = volumeRead { original.volume = v }
    if case .value(let m) = muteRead { original.muted = m }

    var record = OtherAudioHoldRecord(
      id: UUID(), pid: deps.pid, mode: mode.rawValue, createdAt: Date(),
      original: original, volume: .notApplied, mute: .notApplied, media: .nothingPaused)

    switch mode {
    case .nothing:
      return
    case .turnDown:
      if let v = original.volume {
        record.intendedVolume = v * Self.turnDownFactor
        record.volume = .appliedUnconfirmed
      }
    case .mute:
      if original.muted == true {
        // Already muted by the user: nothing to apply, nothing to restore (P2).
      } else if original.muted == false {
        record.intendedMute = true
        record.mute = .appliedUnconfirmed
      } else if original.volume != nil {
        // No mute control: volume-zero fallback.
        record.intendedVolume = 0
        record.volume = .appliedUnconfirmed
      }
    case .pauseMusic:
      record.media = .pending
    }

    let selectedNothing =
      record.volume == .notApplied && record.mute == .notApplied && record.media != .pending
    if selectedNothing {
      let reason =
        (mode == .mute && original.muted == true) ? "already_muted" : "unsupported_output"
      deps.log("hold skipped mode=\(mode.rawValue) device=\(device.uid) reason=\(reason)")
      deps.telemetry.breadcrumb(
        "other_audio skipped", data: ["mode": mode.rawValue, "reason": reason])
      deps.telemetry.recordTakeSummary(
        OtherAudioTakeSummary(
          mode: mode.rawValue, volume: .notApplied, mute: .notApplied, media: .nothingPaused,
          outputTransport: transport, failure: reason == "already_muted" ? nil : reason,
          takeID: takeID))
      releaseSpeakerLeaseIfIdleAndConfirmed()
      return
    }

    // P1: the record is the acknowledgement; no write, no mutation.
    let t0 = deps.nowMicros()
    do {
      try deps.store.write(record)
    } catch {
      deps.log("hold skipped mode=\(mode.rawValue) reason=record_failed")
      deps.telemetry.breadcrumb(
        "other_audio record_failed", data: ["mode": mode.rawValue, "error": Self.errorClass(error)])
      deps.telemetry.recordTakeSummary(
        OtherAudioTakeSummary(
          mode: mode.rawValue, volume: .notApplied, mute: .notApplied, media: .nothingPaused,
          outputTransport: transport, failure: "record_failed", takeID: takeID))
      releaseSpeakerLeaseIfIdleAndConfirmed()
      return
    }
    let recordMicros = deps.nowMicros() - t0

    var current = Live(record: record, backend: backend, transport: transport, takeID: takeID)
    current.recordMicros = recordMicros
    live = current
    deps.telemetry.recordKnownFacts(
      OtherAudioTakeSummary(
        mode: record.mode, volume: record.volume, mute: record.mute, media: record.media,
        outputTransport: transport, recordMicros: recordMicros, holdID: record.id, takeID: takeID))
    deps.log(
      "hold id=\(record.id) opened mode=\(mode.rawValue) device=\(device.uid) record_us=\(recordMicros)"
    )

    if mode == .pauseMusic {
      // No property is selected: nothing to apply, no apply task, no timings.
      startMediaPause(holdID: record.id)
      return
    }

    let holdID = record.id
    let sleep = deps.sleep
    live?.applyTask = Task { @MainActor [weak self] in
      if startDelay > 0 {
        do { try await sleep(startDelay) } catch { return }
      }
      // #4773: the start cue now plays off-main and can begin after `startDelay`;
      // wait until it has really played (or been dropped) so muting never cuts it.
      // The wait follows that cue's own ticket, issued synchronously when the
      // cue's `handle` runs right after this one, never the cue queue's position.
      if let startCueSettled { await startCueSettled() }
      guard let self, let current = self.live, current.record.id == holdID, !Task.isCancelled else {
        return
      }
      self.apply(holdID: holdID, witness: witness)
    }
  }

  /// `Pause music` with no readable output device: the same record-first
  /// shape with an empty device snapshot (no property will ever be applied, so
  /// nothing is restored against it) and transport `none`.
  private func beginMediaOnly(backend: ASRBackendType, takeID: String?) {
    let mode = OtherAudioWhileDictating.pauseMusic
    let record = OtherAudioHoldRecord(
      id: UUID(), pid: deps.pid, mode: mode.rawValue, createdAt: Date(),
      original: OutputVolumeSnapshot(deviceUID: ""), volume: .notApplied, mute: .notApplied,
      media: .pending)
    let t0 = deps.nowMicros()
    do {
      try deps.store.write(record)
    } catch {
      deps.log("hold skipped mode=\(mode.rawValue) reason=record_failed")
      deps.telemetry.breadcrumb(
        "other_audio record_failed", data: ["mode": mode.rawValue, "error": Self.errorClass(error)])
      deps.telemetry.recordTakeSummary(
        OtherAudioTakeSummary(
          mode: mode.rawValue, volume: .notApplied, mute: .notApplied, media: .nothingPaused,
          outputTransport: "none", failure: "record_failed", takeID: takeID))
      return
    }
    var current = Live(record: record, backend: backend, transport: "none", takeID: takeID)
    current.recordMicros = deps.nowMicros() - t0
    live = current
    deps.telemetry.recordKnownFacts(
      OtherAudioTakeSummary(
        mode: record.mode, volume: record.volume, mute: record.mute, media: record.media,
        outputTransport: "none", recordMicros: current.recordMicros, holdID: record.id,
        takeID: takeID))
    deps.log(
      "hold id=\(record.id) opened mode=\(mode.rawValue) device=none record_us=\(current.recordMicros ?? 0)"
    )
    startMediaPause(holdID: record.id)
  }

  // MARK: - Apply (P2, P3, P4)

  private func apply(holdID: UUID, witness: OutputControlWitness?) {
    // #3972 R10: a meeting that started while this hold waited for its start cue wins: the
    // delayed volume change never lands on the call sound.
    if deps.isMeetingCapturing() {
      if live?.record.id == holdID { end(reason: "meeting_recording") }
      return
    }
    guard var current = live, current.record.id == holdID else { return }
    let volume = deps.effects.volume
    let t0 = deps.nowMicros()
    guard let device = volume.device(forUID: current.record.original.deviceUID) else {
      // The device left before we touched it: nothing was applied (P2 for both).
      if current.record.volume == .appliedUnconfirmed { current.record.volume = .notApplied }
      if current.record.mute == .appliedUnconfirmed { current.record.mute = .notApplied }
      current.applied = true
      live = current
      persist(current.record)
      deps.log("hold id=\(holdID) apply skipped reason=device_gone")
      return
    }

    func currentControls() -> Bool {
      guard let witness else { return current.record.original.layout == nil }
      return witness.device.id == device && witness.device.uid == managedOutput
        && witness.isCurrent()
    }

    if current.record.volume == .appliedUnconfirmed, let intended = current.record.intendedVolume {
      // Re-read: a change during the cue delay means the user moved it (P2).
      if case .value(let now) = volume.readVolume(of: device),
        let original = current.record.original.volume,
        current.record.original.matches(now, original, tolerance: Self.volumeTolerance),
        currentControls()
      {
        if volume.setVolume(intended, of: device, witness: witness) {
          if case .value(let readBack) = volume.volumeAfterApply(of: device, witness: witness),
            // The slider may quantize the requested value. Own the actual
            // reduction, never a stale read of the unchanged positive level.
            witness == nil
              || (currentControls() && (0...1).contains(readBack)
                && (readBack < original || original == 0 && readBack == 0))
          {
            current.record.appliedVolume = readBack
            current.record.volume = .applied
          }  // else stays appliedUnconfirmed (P4)
        } else if witness == nil {
          current.record.volume = .notApplied
        }
      } else {
        current.record.volume = .notApplied
      }
    }

    if current.record.mute == .appliedUnconfirmed, let intended = current.record.intendedMute {
      if case .value(let now) = volume.readMute(of: device),
        let original = current.record.original.muted, now == original, currentControls()
      {
        if volume.setMute(intended, of: device, witness: witness) {
          if case .value(let readBack) = volume.readMute(of: device),
            witness == nil || (currentControls() && readBack == intended)
          {
            current.record.appliedMute = readBack
            current.record.mute = .applied
          }
        } else if witness == nil {
          current.record.mute = .notApplied
        }
      } else {
        current.record.mute = .notApplied
      }
    }

    current.applied = true
    live = current
    persist(current.record)
    // The record write is part of what the transition path pays for (plan §8).
    current.applyMicros = deps.nowMicros() - t0 + (current.recordMicros ?? 0)
    live = current
    deps.telemetry.recordKnownFacts(
      OtherAudioTakeSummary(
        mode: current.record.mode, volume: current.record.volume, mute: current.record.mute,
        media: current.record.media, outputTransport: current.transport,
        applyMicros: current.applyMicros, recordMicros: current.recordMicros,
        failure: current.failure, mediaRoute: current.mediaRoute,
        adapterFailure: current.adapterFailure, holdID: holdID, takeID: current.takeID))
    deps.log(
      "hold id=\(holdID) applied mode=\(current.record.mode) volume=\(current.record.volume.rawValue) "
        + "mute=\(current.record.mute.rawValue) elapsed_us=\(current.applyMicros ?? -1)")
  }

  /// The second and later writes: a failure keeps the live obligation and the
  /// in-memory read-back (R4); only the recovery copy is known stale.
  private func persist(_ record: OtherAudioHoldRecord) {
    do {
      try deps.store.update(id: record.id) { $0 = record }
    } catch {
      deps.log("hold id=\(record.id) record_stale error=\(Self.errorClass(error))")
      deps.telemetry.breadcrumb(
        "other_audio record_stale", data: ["error": Self.errorClass(error)])
    }
  }

  // MARK: - Media (M1-M4)

  private func startMediaPause(holdID: UUID) {
    deps.effects.media.pause(holdID: holdID) { [weak self] outcome in
      guard let self else { return }
      self.noteMediaRoute(holdID, outcome)
      switch outcome.result {
      case .paused(let targets):
        self.mutateRecord(holdID) { $0.pausedTargets = targets }
        self.deps.log(
          "hold id=\(holdID) media paused count=\(targets.count) route=\(outcome.route.rawValue)")
      case .nothingPlaying:
        self.settleMedia(holdID, .nothingPaused, reason: nil)
      case .consentNeeded:
        self.settleMedia(holdID, .nothingPaused, reason: "consent_needed")
      case .consentDenied:
        self.settleMedia(holdID, .nothingPaused, reason: "consent_denied")
      case .failed:
        self.settleMedia(holdID, .nothingPaused, reason: "media_failed")
      }
    }
  }

  /// Keeps the route facts on the live take (the summary carries them) or, for
  /// an outcome that lands after the take ended, on the pending settlement.
  private var lateRoutes: [UUID: (route: String, adapterFailure: String?)] = [:]

  private func noteMediaRoute(_ holdID: UUID, _ outcome: MediaPauseOutcome) {
    let route = outcome.route.rawValue
    if var current = live, current.record.id == holdID {
      current.mediaRoute = route
      current.adapterFailure = outcome.adapterFailure
      live = current
    } else if deps.store.read(id: holdID)?.media == .pending {
      lateRoutes[holdID] = (route, outcome.adapterFailure)
    }
    var data = ["route": route]
    if let failure = outcome.adapterFailure { data["adapter_failure"] = failure }
    deps.telemetry.breadcrumb("other_audio media route", data: data)
    if let failure = outcome.adapterFailure {
      deps.log("hold id=\(holdID) adapter unavailable reason=\(failure) route=\(route)")
    }
  }

  private func settleMedia(
    _ holdID: UUID, _ disposition: OtherAudioMediaDisposition, reason: String?
  ) {
    // Whatever happens below, this hold's late route entry is spent here.
    defer {
      lateRoutes.removeValue(forKey: holdID)
      if mediaResumesPending.remove(holdID) != nil {
        releaseSettleWaitersIfIdle()
      }
      releaseSpeakerLeaseIfIdleAndConfirmed()
    }
    // A hold's media settles ONCE (M1 -> M2/M3/M4). A pause outcome that arrives
    // after the resume already settled it (consent prompt answered minutes
    // later, live UAT 2026-09-15) must not rewrite a final disposition.
    let current = (live?.record.id == holdID) ? live?.record : deps.store.read(id: holdID)
    guard current?.media == .pending else { return }
    mutateRecord(holdID) { $0.media = disposition }
    if let reason {
      deps.telemetry.breadcrumb("other_audio media", data: ["reason": reason])
      if var current = live, current.record.id == holdID {
        current.failure = reason
        live = current
      }
    }
    let late = lateRoutes[holdID]
    let onLive = (live?.record.id == holdID) ? live : nil
    deps.telemetry.recordMediaSettled(
      disposition, holdID: holdID, failure: reason,
      route: onLive?.mediaRoute ?? late?.route,
      adapterFailure: onLive?.adapterFailure ?? late?.adapterFailure)
    deps.log(
      "hold id=\(holdID) media settled disposition=\(disposition.rawValue) reason=\(reason ?? "none")"
    )
    retireIfResolved(holdID)
  }

  /// Mutates the live copy when this hold is still live, and always the record on
  /// disk (a late completion for an ended hold still reaches its own file, R5).
  private func mutateRecord(_ holdID: UUID, _ mutate: (inout OtherAudioHoldRecord) -> Void) {
    if var current = live, current.record.id == holdID {
      mutate(&current.record)
      live = current
      persist(current.record)
      return
    }
    do {
      try deps.store.update(id: holdID, mutate)
    } catch {
      deps.log("hold id=\(holdID) record_stale error=\(Self.errorClass(error))")
      deps.telemetry.breadcrumb(
        "other_audio record_stale", data: ["error": Self.errorClass(error)])
    }
  }

  // MARK: - End (P5-P9), retirement (R1-R5)

  private func end(reason: String) {
    guard var current = live else { return }
    current.applyTask?.cancel()
    current.applyTask = nil
    let holdID = current.record.id

    if !current.applied {
      // Nothing was written; the selected properties were never applied (P2).
      if current.record.volume == .appliedUnconfirmed { current.record.volume = .notApplied }
      if current.record.mute == .appliedUnconfirmed { current.record.mute = .notApplied }
    }

    live = nil
    // The route facts outlive the live take: the media half settles after it.
    if current.record.media == .pending, let route = current.mediaRoute {
      lateRoutes[holdID] = (route, current.adapterFailure)
    }

    let hasPropertyObligation =
      current.record.volume.blocksRetirement || current.record.mute.blocksRetirement

    if !current.applied || !hasPropertyObligation {
      persist(current.record)
    }

    if current.record.media == .pending {
      mediaResumesPending.insert(holdID)
      deps.effects.media.resume(holdID: holdID) { [weak self] outcome in
        guard let self else { return }
        switch outcome {
        case .resumed: self.settleMedia(holdID, .resumed, reason: nil)
        case .nothingToResume: self.settleMedia(holdID, .nothingPaused, reason: nil)
        case .sourceChanged: self.settleMedia(holdID, .sourceChanged, reason: nil)
        case .failed: self.settleMedia(holdID, .resumeFailed, reason: "resume_failed")
        }
      }
    }

    guard hasPropertyObligation else {
      deps.log(
        "hold id=\(holdID) restored reason=\(reason) volume=\(current.record.volume.rawValue) "
          + "mute=\(current.record.mute.rawValue) media=\(current.record.media.rawValue) "
          + "elapsed_us=-1")
      deps.telemetry.breadcrumb(
        "other_audio restored",
        data: [
          "mode": current.record.mode, "volume": current.record.volume.rawValue,
          "mute": current.record.mute.rawValue, "media": current.record.media.rawValue,
        ])
      deps.telemetry.recordTakeSummary(
        OtherAudioTakeSummary(
          mode: current.record.mode, volume: current.record.volume, mute: current.record.mute,
          media: current.record.media, outputTransport: current.transport,
          applyMicros: current.applyMicros, restoreMicros: nil,
          recordMicros: current.recordMicros, failure: current.failure,
          mediaRoute: current.mediaRoute, adapterFailure: current.adapterFailure,
          holdID: holdID, takeID: current.takeID))
      retireIfResolved(holdID)
      finishGateCycleIfIdle()
      return
    }

    if current.record.volume == .applied, current.record.appliedVolume == nil {
      deps.telemetry.captureDefect("applied volume without read-back", data: ["property": "volume"])
    }
    if current.record.mute == .applied, current.record.appliedMute == nil {
      deps.telemetry.captureDefect("applied mute without read-back", data: ["property": "mute"])
    }

    deps.telemetry.recordKnownFacts(
      OtherAudioTakeSummary(
        mode: current.record.mode, volume: current.record.volume, mute: current.record.mute,
        media: current.record.media, outputTransport: current.transport,
        applyMicros: current.applyMicros, restoreMicros: nil,
        recordMicros: current.recordMicros, failure: current.failure,
        mediaRoute: current.mediaRoute, adapterFailure: current.adapterFailure,
        holdID: holdID, takeID: current.takeID))

    let phase = OutputRestorePhase()
    let entry = ActiveRestore(
      record: current.record, phase: phase, startedAtMicros: deps.nowMicros(),
      mode: current.record.mode, transport: current.transport,
      applyMicros: current.applyMicros, recordMicros: current.recordMicros,
      media: current.record.media, failure: current.failure,
      mediaRoute: current.mediaRoute, adapterFailure: current.adapterFailure,
      takeID: current.takeID)
    activeRestore = entry
    _ = openGateIfNeeded()

    let request = OutputRestoreRequest(
      original: current.record.original,
      volume: current.record.volume,
      mute: current.record.mute,
      appliedVolume: current.record.appliedVolume,
      appliedMute: current.record.appliedMute,
      intendedVolume: current.record.intendedVolume,
      intendedMute: current.record.intendedMute,
      tolerance: Self.volumeTolerance,
      isOrphan: false,
      phase: phase)
    deps.effects.volume.restore(request) { [weak self] result in
      self?.finishLiveRestore(reason: reason, entry: entry, result: result)
    }
  }

  private func retainUnconfirmed(_ record: OtherAudioHoldRecord) {
    if record.original.layout != nil {
      pendingRecovery[record.id] = record
    } else {
      unconfirmedSpeakerChangeHeld = true
    }
  }

  /// The disk copy can lag the hardware. A write that may still be in effect
  /// and a stale recovery record both preclude another reduction on this output.
  private func settleRestore(_ entry: ActiveRestore, result: OutputRestoreResult) {
    var record = entry.record
    record.volume = result.volume
    record.mute = result.mute
    mutateRecord(entry.id) {
      $0.volume = result.volume
      $0.mute = result.mute
    }
    let disk = record.original.layout == nil ? nil : deps.store.read(id: entry.id)
    let stale =
      record.original.layout != nil
      && (disk?.volume != result.volume || disk?.mute != result.mute)
    if !result.confirmedRestored || stale {
      retainUnconfirmed(stale ? entry.record : record)
      currentGateCancelled = true
    } else {
      pendingRecovery.removeValue(forKey: entry.id)
    }
  }

  private func finishLiveRestore(
    reason: String, entry: ActiveRestore, result: OutputRestoreResult
  ) {
    guard activeRestore?.phase === entry.phase else { return }
    activeRestore = nil
    let holdID = entry.id

    if result.wasAbandoned || entry.phase.wasAbandoned {
      retainUnconfirmed(entry.record)
      finishGateCycleIfIdle(cancelled: true)
      return
    }

    let restoreMicros = max(0, deps.nowMicros() - entry.startedAtMicros)
    settleRestore(entry, result: result)
    let currentMedia = deps.store.read(id: holdID)?.media ?? entry.media

    deps.log(
      "hold id=\(holdID) restored reason=\(reason) volume=\(result.volume.rawValue) "
        + "mute=\(result.mute.rawValue) media=\(currentMedia.rawValue) "
        + "elapsed_us=\(restoreMicros)")
    deps.telemetry.breadcrumb(
      "other_audio restored",
      data: [
        "mode": entry.mode, "volume": result.volume.rawValue,
        "mute": result.mute.rawValue, "media": currentMedia.rawValue,
      ])
    deps.telemetry.recordTakeSummary(
      OtherAudioTakeSummary(
        mode: entry.mode, volume: result.volume, mute: result.mute,
        media: currentMedia, outputTransport: entry.transport,
        applyMicros: entry.applyMicros, restoreMicros: restoreMicros,
        recordMicros: entry.recordMicros,
        failure: entry.failure
          ?? ((result.volume == .unresolved || result.mute == .unresolved
            || result.volume.blocksRetirement || result.mute.blocksRetirement)
            ? "restore_failed" : nil),
        mediaRoute: entry.mediaRoute, adapterFailure: entry.adapterFailure,
        holdID: holdID, takeID: entry.takeID))
    retireIfResolved(holdID)
    if !queuedOrphans.isEmpty {
      pumpOrphans()
    } else {
      finishGateCycleIfIdle()
    }
  }

  /// R1 against the PERSISTED copy (R4): a final update that failed to reach disk
  /// leaves the record for the next launch rather than deleting it on an
  /// in-memory verdict nothing recorded.
  private func retireIfResolved(_ holdID: UUID) {
    if deps.store.removeIfResolved(id: holdID) {
      deps.log("record retired id=\(holdID)")
    }
  }

  // MARK: - Settings page reads

  /// Whether the CURRENT default output can carry this mode: `turnDown` needs a
  /// settable volume, `mute` a settable mute or the volume fallback. Reads only;
  /// `pauseMusic` and `nothing` are always available.
  func isModeAvailable(_ mode: OtherAudioWhileDictating) -> Bool {
    switch mode {
    case .nothing, .pauseMusic:
      return true
    case .turnDown, .mute:
      guard let deviceID = deps.defaultOutputDeviceID() else { return false }
      // A read FAILURE does not prove the device lacks the capability.
      let volumeRead = deps.effects.volume.readVolume(of: deviceID)
      if mode == .turnDown { return volumeRead != .unsupported }
      let muteRead = deps.effects.volume.readMute(of: deviceID)
      return muteRead != .unsupported || volumeRead != .unsupported
    }
  }

  /// Probes the adapter off the main actor and, only when it cannot answer on
  /// this Mac, raises the Automation prompt for running players so it lands
  /// when the user picks `Pause music` rather than mid-take. `completion`
  /// reports whether "pause anything" is available here.
  func preflightConsent(completion: @escaping @MainActor (Bool) -> Void = { _ in }) {
    deps.effects.media.preflightConsent(completion: completion)
  }

  // MARK: - Launch and quit

  /// #4971: Opens the continuous launch gate synchronously on `@MainActor`, then claims and
  /// restores every dead-PID record off the main thread without blocking launch UI or hotkeys.
  func adoptOrphans() {
    guard !quitting else { return }
    guard !adoptionClaiming else { return }
    guard withdrawFormatChange() else {
      adoptAfterChange = true
      return
    }
    adoptionClaiming = true
    orphansPausedForMeeting = false
    _ = openGateIfNeeded()
    let currentPID = deps.pid
    let excluding = ownedOrphanIDs
    let isAlive = deps.isProcessAlive
    deps.store.claimOrphans(
      forPID: currentPID,
      excluding: excluding,
      isProcessAlive: isAlive,
      rejected: { [weak self] name in
        guard let self else { return }
        self.deps.log("record rejected name=\(name)")
        self.deps.telemetry.breadcrumb("other_audio record_rejected", data: [:])
      },
      completion: { [weak self] claimed in
        guard let self else { return }
        self.handleClaimedOrphans(claimed)
      })
  }

  private func handleClaimedOrphans(_ claimResult: OtherAudioHoldStore.OrphansClaimResult) {
    adoptionClaiming = false
    let quitExpired =
      quitting
      && (quitDeadline.map { (quitNow?() ?? ContinuousClock.now) >= $0 } ?? true)
    if quitting || quitExpired || orphansPausedForMeeting {
      // Leave claimed records intact on disk for next launch; authorize zero restores/resumes.
      cleanupGateOnQuit(cancelled: true)
      releaseSpeakerLeaseIfIdleAndConfirmed()
      releaseSettleWaitersIfIdle()
      notifyQuitWaitersIfReady()
      return
    }
    let claimed: [OtherAudioHoldRecord]
    switch claimResult {
    case .claimed(let records):
      needsOrphanRetry = false
      claimed = records
    case .deferredForLeaseContention:
      needsOrphanRetry = true
      if let skipped = deferredBegin, skipped.mode != .pauseMusic {
        deferredBegin = nil
        deps.log("hold skipped mode=\(skipped.mode.rawValue) reason=cross_process_owned")
        deps.telemetry.breadcrumb(
          "other_audio skipped",
          data: ["mode": skipped.mode.rawValue, "reason": "cross_process_owned"])
        deps.telemetry.recordTakeSummary(
          OtherAudioTakeSummary(
            mode: skipped.mode.rawValue, volume: .notApplied, mute: .notApplied,
            media: .nothingPaused, outputTransport: nil, failure: "cross_process_owned",
            takeID: skipped.takeID))
      }
      finishGateCycleIfIdle()
      return
    }
    var pendingProperties: [OtherAudioHoldRecord] = []
    for record in claimed {
      guard ownedOrphanIDs.insert(record.id).inserted else { continue }
      deps.log("orphan adopted id=\(record.id) mode=\(record.mode)")
      if record.volume.blocksRetirement || record.mute.blocksRetirement {
        pendingProperties.append(record)
      } else {
        deps.telemetry.breadcrumb(
          "other_audio orphan adopted",
          data: [
            "mode": record.mode, "volume": record.volume.rawValue, "mute": record.mute.rawValue,
          ])
        startOrphanMediaIfNeeded(record)
      }
    }
    queuedOrphans.append(contentsOf: pendingProperties)
    pumpOrphans()
  }

  private func pumpOrphans() {
    guard !pumpingOrphans else { return }
    pumpingOrphans = true
    defer { pumpingOrphans = false }

    while activeRestore == nil, !queuedOrphans.isEmpty {
      let deadlineExpired =
        quitting
        && (quitDeadline.map { (quitNow?() ?? ContinuousClock.now) >= $0 } ?? true)
      if quitting || deadlineExpired || orphansPausedForMeeting {
        pauseUnstartedOrphansOnDisk()
        finishGateCycleIfIdle(cancelled: true)
        return
      }

      let record = queuedOrphans.removeFirst()
      let phase = OutputRestorePhase()
      let entry = ActiveRestore(
        record: record, phase: phase, startedAtMicros: deps.nowMicros(),
        mode: record.mode, transport: nil, applyMicros: nil, recordMicros: nil,
        media: record.media, failure: nil, mediaRoute: nil, adapterFailure: nil, takeID: nil)
      activeRestore = entry
      _ = openGateIfNeeded()

      let request = OutputRestoreRequest(
        original: record.original,
        volume: record.volume,
        mute: record.mute,
        appliedVolume: record.appliedVolume,
        appliedMute: record.appliedMute,
        intendedVolume: record.intendedVolume,
        intendedMute: record.intendedMute,
        tolerance: Self.volumeTolerance,
        isOrphan: true,
        phase: phase)

      deps.effects.volume.restore(request) { [weak self] result in
        guard let self else { return }
        self.finishOrphanRestore(record: record, entry: entry, result: result)
        // A synchronous result is already inside the pump's loop.
        if !self.pumpingOrphans { self.pumpOrphans() }
      }
      if activeRestore != nil {
        // Worker dispatched asynchronously; exit loop cleanly until callback arrives.
        return
      }
    }

    if activeRestore == nil && queuedOrphans.isEmpty {
      // The deferred begin may need its own single guarded reconciliation.
      pumpingOrphans = false
      finishGateCycleIfIdle()
    }
  }

  private func finishOrphanRestore(
    record: OtherAudioHoldRecord,
    entry: ActiveRestore,
    result: OutputRestoreResult
  ) {
    guard activeRestore?.phase === entry.phase else { return }
    activeRestore = nil

    if result.wasAbandoned || entry.phase.wasAbandoned {
      retainUnconfirmed(entry.record)
      currentGateCancelled = true
      ownedOrphanIDs.remove(entry.id)
      return
    }

    settleRestore(entry, result: result)
    let persisted = deps.store.read(id: record.id) ?? record
    deps.telemetry.breadcrumb(
      "other_audio orphan adopted",
      data: [
        "mode": persisted.mode, "volume": result.volume.rawValue, "mute": result.mute.rawValue,
      ])

    guard !quitting, !orphansPausedForMeeting else {
      retireIfResolved(record.id)
      return
    }
    startOrphanMediaIfNeeded(persisted)
  }

  private func startOrphanMediaIfNeeded(_ record: OtherAudioHoldRecord) {
    if record.media == .pending, !record.pausedTargets.isEmpty {
      let holdID = record.id
      mediaResumesPending.insert(holdID)
      deps.effects.media.resumeOrphan(holdID: holdID, targets: record.pausedTargets) {
        [weak self] outcome in
        guard let self else { return }
        switch outcome {
        case .resumed: self.settleMedia(holdID, .resumed, reason: nil)
        case .nothingToResume: self.settleMedia(holdID, .nothingPaused, reason: nil)
        case .sourceChanged: self.settleMedia(holdID, .sourceChanged, reason: nil)
        case .failed: self.settleMedia(holdID, .resumeFailed, reason: "resume_failed")
        }
      }
    } else {
      if record.media == .pending {
        mutateRecord(record.id) { $0.media = .nothingPaused }
      }
      retireIfResolved(record.id)
      if deps.store.read(id: record.id) == nil {
        ownedOrphanIDs.remove(record.id)
      }
    }
  }

  /// Bounded normal Quit entry after History commit + Dictionary quit approval.
  /// Returns `true` immediately when safe to quit now; otherwise `false` and invokes `reply(true)`
  /// once active restoration completes or `deadlineAt` expires.
  @discardableResult
  func confirmedQuit(
    until deadlineAt: ContinuousClock.Instant,
    now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
    reply: @escaping @MainActor (Bool) -> Void
  ) -> Bool {
    quitting = true
    interruptFormatChange()
    cancelPendingBegin()
    quitDeadline = deadlineAt
    quitNow = now
    pauseUnstartedOrphansOnDisk()

    if now() >= deadlineAt {
      cancelLiveUnappliedWithoutHAL()
      _ = activeRestore?.phase.abandonIfReading()
      if let current = activeRestore, current.phase.wasAbandoned {
        retainUnconfirmed(current.record)
      }
      cleanupGateOnQuit(cancelled: true)
      return true
    }

    if live != nil {
      end(reason: "quit")
    }

    let hasPendingWork = adoptionClaiming || activeRestore != nil || !queuedOrphans.isEmpty
    guard hasPendingWork else {
      cleanupGateOnQuit(cancelled: false)
      releaseSpeakerLeaseIfIdleAndConfirmed()
      return true
    }

    let waiter = QuitWaiterBox()
    let quitSleep = deps.quitSleep
    let timer = Task { @MainActor [weak self] in
      if now() < deadlineAt {
        try? await quitSleep(deadlineAt)
      }
      guard !Task.isCancelled, let self, !waiter.fired else { return }
      waiter.fired = true
      _ = self.activeRestore?.phase.abandonIfReading()
      if let current = self.activeRestore, current.phase.wasAbandoned {
        self.retainUnconfirmed(current.record)
      }
      self.pauseUnstartedOrphansOnDisk()
      self.cleanupGateOnQuit(cancelled: true)
      reply(true)
    }
    quitWaiters.append { [weak waiter] in
      guard let waiter, !waiter.fired else { return }
      waiter.fired = true
      timer.cancel()
      reply(true)
    }
    return false
  }

  /// Cocoa `applicationWillTerminate`: cleans up deferred/unapplied intent without HAL calls
  /// and leaves any in-flight `outputRestoreGate` undisturbed.
  func finishForTermination() {
    quitting = true
    interruptFormatChange()
    cancelPendingBegin()
    cancelLiveUnappliedWithoutHAL()
    pauseUnstartedOrphansOnDisk()
    _ = activeRestore?.phase.abandonIfReading()
  }

  private func cancelLiveUnappliedWithoutHAL() {
    guard var current = live else { return }
    current.applyTask?.cancel()
    current.applyTask = nil
    if !current.applied {
      if current.record.volume == .appliedUnconfirmed { current.record.volume = .notApplied }
      if current.record.mute == .appliedUnconfirmed { current.record.mute = .notApplied }
    }
    live = nil
    persist(current.record)
    retireIfResolved(current.record.id)
  }

  private func openGateIfNeeded() -> OutputRestoreCueGate {
    if let gate { return gate }
    currentGateCancelled = false
    let created = OutputRestoreCueGate()
    gate = created
    return created
  }

  private func cancelQueuedCuesKeepingHoldGate() {
    currentGateCancelled = true
    gate?.cancelAll()
    if activeRestore != nil {
      currentGateCancelled = false
      gate = OutputRestoreCueGate()
    } else {
      gate = nil
    }
  }

  private func cleanupGateOnQuit(cancelled: Bool) {
    if cancelled || currentGateCancelled {
      gate?.cancelAll()
    } else {
      gate?.release()
    }
    currentGateCancelled = false
    gate = nil
  }

  private func pauseUnstartedOrphansOnDisk() {
    orphansPausedForMeeting = true
    let remaining = queuedOrphans
    queuedOrphans.removeAll()
    for record in remaining {
      if record.original.layout != nil { retainUnconfirmed(record) }
      ownedOrphanIDs.remove(record.id)
    }
  }

  private func releaseSpeakerLeaseIfIdleAndConfirmed() {
    guard speakersIdle, reservation == nil, pendingRecovery.isEmpty,
      !orphansPausedForMeeting, !unconfirmedSpeakerChangeHeld
    else { return }
    deps.store.releaseSpeakerLeaseIfHeld()
  }

  private func notifyQuitWaitersIfReady() {
    guard quitting, !adoptionClaiming, activeRestore == nil, queuedOrphans.isEmpty else { return }
    let waiters = quitWaiters
    quitWaiters.removeAll()
    for waiter in waiters { waiter() }
  }

  private func runDeferredBeginIfReady() {
    guard !quitting, !isHoldGateOpen, live == nil, !deps.isMeetingCapturing(),
      let next = deferredBegin
    else { return }
    if needsOrphanRetry, next.mode != .pauseMusic {
      needsOrphanRetry = false
      adoptOrphans()
      return
    }
    deferredBegin = nil
    begin(next)
  }

  private func finishGateCycleIfIdle(cancelled: Bool = false) {
    if cancelled { currentGateCancelled = true }
    guard !adoptionClaiming, activeRestore == nil, queuedOrphans.isEmpty else { return }
    if currentGateCancelled {
      gate?.cancelAll()
    } else {
      gate?.release()
    }
    currentGateCancelled = false
    gate = nil
    releaseSettleWaitersIfIdle()
    notifyQuitWaitersIfReady()
    runDeferredBeginIfReady()
    releaseSpeakerLeaseIfIdleAndConfirmed()
    notifySpeakerAvailable()
  }

  private static func errorClass(_ error: any Error) -> String {
    let ns = error as NSError
    return "\(ns.domain)#\(ns.code)"
  }
}
