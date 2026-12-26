import AVFoundation
import EnviousWisprCore
import Foundation
import os

/// Which half of a pair is playing.
enum RecordingSoundMoment: String, CaseIterable, Sendable {
  case start
  case stop
}

/// Exact-once, per-backend start/stop sound cue (#1342). Tracks which pairing
/// was active when a recording STARTED so the stop cue always matches, even
/// if the user changes the toggle or pairing mid-recording. A pure function
/// cannot do this — the FSM notifications this reads from can repeat or chain
/// (`.transcribing` then later `.complete`), so exact-once needs a snapshot,
/// not a stateless read at each call site.
///
/// **Capture-overlap tradeoff (Codex code-diff review r1).** The start cue
/// necessarily plays WHILE capture is active — that is the point, instant
/// confirmation — and the stop cue can play just before
/// `audioCapture.stopCapture()` finishes, since no public `PipelineState`
/// marks capture teardown complete (traced in the #1342 plan's grounded
/// review). Accepted, not overlooked: both cues are short (90-220ms) and
/// quiet relative to speech, matching how other apps' record start/stop
/// chimes behave; kernel-level teardown-complete plumbing to close this
/// window was evaluated and rejected as unneeded for an "instant
/// acknowledgement" cue. Verified empirically, not just asserted, via the
/// Live UAT cue-contamination check (`docs/feature-requests/issue-1342-*.md`
/// §11.1).
@MainActor
struct RecordingSoundCue {
  typealias Playback = @MainActor (
    _ pairing: RecordingSoundPairing,
    _ moment: RecordingSoundMoment
  ) -> Bool

  private typealias StartPlayback = @MainActor (
    _ pairing: RecordingSoundPairing,
    _ backend: ASRBackendType,
    _ outputGate: OutputRestoreCueGate?
  ) -> StartCueTicket?

  private typealias StopPlayback = @MainActor (
    _ pairing: RecordingSoundPairing,
    _ backend: ASRBackendType,
    _ matchingStart: StartCueTicket?,
    _ outputGate: OutputRestoreCueGate?
  ) -> Bool

  /// #1413: an upper bound on every `*_start.wav`, bound by
  /// `RecordingSoundCueTests.recordingSoundAssetIsUsable`. The other-audio hold
  /// waits this long after the start cue is INVOKED before lowering the output,
  /// so the cue is not cut; the longest start asset measures 0.20 s.
  static let longestStartCueSeconds: TimeInterval = 0.25

  private struct ActiveCue {
    let pairing: RecordingSoundPairing
    let startTicket: StartCueTicket?
  }

  private var activeByBackend: [ASRBackendType: ActiveCue] = [:]
  private let startPlayback: StartPlayback
  private let stopPlayback: StopPlayback
  private let recordingEntered: @MainActor () -> Void

  private let settle: @Sendable (ASRBackendType) async -> Void

  init() {
    self.init(player: .shared)
  }

  /// Inject a dedicated off-main cue player (production uses `.shared`).
  init(player: RecordingSoundCuePlayer) {
    startPlayback = { pairing, backend, outputGate in
      player.enqueueStart(pairing: pairing, backend: backend, outputGate: outputGate)
    }
    stopPlayback = { pairing, backend, matchingStart, outputGate in
      player.enqueueStop(
        pairing: pairing, backend: backend, matchingStart: matchingStart, outputGate: outputGate)
    }
    recordingEntered = { player.noteRecordingEntered() }
    settle = { backend in
      await player.waitForQueuedStartCue(
        backend: backend, cueLength: .seconds(Self.longestStartCueSeconds))
    }
  }

  /// Test seam — inject a synchronous `@MainActor` spy instead of real audio playback.
  init(playback: @escaping Playback) {
    startPlayback = { pairing, _, outputGate in
      if let outputGate {
        let sentinel = StartCueTicket(issuedAt: .now)
        outputGate.onRestore(
          submit: {
            DispatchQueue.main.async { _ = playback(pairing, .start) }
          },
          cancel: {
            if !sentinel.closeAdmission() { sentinel.resolve(nil) }
          })
        return sentinel
      }
      return playback(pairing, .start) ? StartCueTicket(issuedAt: .now) : nil
    }
    stopPlayback = { pairing, _, _, outputGate in
      if let outputGate {
        outputGate.onRestore(
          submit: {
            DispatchQueue.main.async { _ = playback(pairing, .stop) }
          },
          cancel: {})
        return true
      }
      return playback(pairing, .stop)
    }
    recordingEntered = {}
    settle = { _ in }
  }

  /// #4773: a real recording started; drop any Settings preview chime still
  /// queued. The coordinator calls this first on every `.recording` transition,
  /// chimes on or off, before the other-audio hold or the start cue.
  func noteRecordingEntered() {
    recordingEntered()
  }

  /// #4773: suspends until `backend`'s start cue for this recording has played
  /// (plus `longestStartCueSeconds`) or been dropped. The other-audio hold awaits
  /// this before lowering the output, because off-main playback can start the
  /// cue later than the moment it was invoked.
  func startCueSettled(for backend: ASRBackendType) -> @Sendable () async -> Void {
    let settle = settle
    return { await settle(backend) }
  }

  /// Call on every `PipelineState` transition for one backend. Fires start
  /// exactly once on entry to `.recording` (state-gated: refuses if this
  /// backend already has an active pairing, rather than re-checking after the
  /// fact). Fires stop exactly once on the FIRST transition away from
  /// `.recording`, to whichever state arrives first — normal stop, direct
  /// cancel, capture stall, or dead-mic all land here identically. Cold-start
  /// `.loadingModel` reachable BEFORE `.recording` is a safe no-op: nothing is
  /// in the dictionary yet to consume.
  mutating func handle(
    _ state: PipelineState,
    backend: ASRBackendType,
    enabled: Bool,
    selectedPairing: RecordingSoundPairing,
    outputGate: OutputRestoreCueGate? = nil
  ) {
    switch state {
    case .recording:
      guard activeByBackend[backend] == nil, enabled else { return }
      // Only arm the matching stop cue if the start cue actually played — a
      // failed start (e.g. no audio output available) must never leave a
      // "phantom" session that plays an unmatched stop cue later (Codex
      // code-diff review r3). For async `RecordingSoundCuePlayer`, the worker
      // enforces this same `#1342` invariant via `startedBackends`.
      guard let ticket = startPlayback(selectedPairing, backend, outputGate) else { return }
      activeByBackend[backend] = ActiveCue(pairing: selectedPairing, startTicket: ticket)
    // #1891: an advisory means the recording ended, so it plays the stop cue
    // exactly like every other non-recording state.
    case .idle, .loadingModel, .transcribing, .polishing, .complete, .error,
      .advisory:
      guard let active = activeByBackend.removeValue(forKey: backend) else { return }
      _ = stopPlayback(active.pairing, backend, active.startTicket, outputGate)
    }
  }

  /// Direct, ungated playback for Settings-page preview — deliberately does
  /// NOT go through `handle`/the enabled guard/the snapshot, since preview
  /// must work even while the master toggle is off and previews a SPECIFIC
  /// card, not necessarily the persisted selection.
  @discardableResult
  static func play(pairing: RecordingSoundPairing, moment: RecordingSoundMoment) -> Bool {
    RecordingSoundCuePlayer.shared.enqueue(pairing: pairing, moment: moment, backend: nil)
  }
}

/// Independent of the single replaceable restore-gate slot. A cue owns its
/// place from enqueue through cancellation, refusal or actual end of playback.
@MainActor
final class RecordingCueActivity {
  nonisolated init() {}

  /// A verified binding, ordinary release and cancellation share one claim.
  /// A failed bind consumes neither playback nor the original cue deadline.
  struct Submission: Sendable {
    let id: UUID
    let attempt: @Sendable (String?, @escaping @Sendable () -> Bool) -> Void
    let onCancel: @Sendable () -> Void
    private let available = OSAllocatedUnfairLock(initialState: true)

    var pending: Bool { available.withLock { $0 } }

    private func claim() -> Bool {
      available.withLock { open in
        defer { open = false }
        return open
      }
    }

    func submit(boundTo uid: String? = nil) {
      if pending { attempt(uid, claim) }
    }

    func cancel() {
      if claim() { onCancel() }
    }
  }

  private struct Pending { var outputUID: String? }
  private var pending: [UUID: Pending] = [:]
  private var waiting: (outputUID: String, notify: @MainActor () -> Void)?
  private var intercept: (@MainActor (Submission) -> Void)?

  // Until actual playback, the default can change under a queued cue (for
  // example on the restore gate). Never infer its route from a prior take.
  private func conflicts(with outputUID: String) -> Bool {
    pending.values.contains { $0.outputUID == nil || $0.outputUID == outputUID }
  }

  func reserve(
    outputUID: String,
    whenIdle: @escaping @MainActor () -> Void,
    intercept: @escaping @MainActor (Submission) -> Void
  ) -> Bool {
    guard self.intercept == nil else { return false }
    guard !conflicts(with: outputUID) else {
      waiting = (outputUID, whenIdle)
      return false
    }
    waiting = nil
    self.intercept = intercept
    return true
  }

  func release() { intercept = nil }

  func begin() -> UUID {
    let id = UUID()
    pending[id] = Pending()
    return id
  }

  func playing(_ id: UUID, on outputUID: String) {
    guard !outputUID.isEmpty, pending[id] != nil else { return }
    pending[id]?.outputUID = outputUID
    notifyIfReady()
  }

  func finish(_ id: UUID) {
    guard pending.removeValue(forKey: id) != nil else { return }
    notifyIfReady()
  }

  private func notifyIfReady() {
    guard let waiting, !conflicts(with: waiting.outputUID) else { return }
    self.waiting = nil
    waiting.notify()
  }

  func submit(_ work: Submission) {
    if let intercept { intercept(work) } else { work.submit() }
  }
}

protocol RecordingSoundPlayback: AnyObject {
  var outputUID: String? { get }
  func bind(to uid: String) -> Bool
  var isPlaying: Bool { get }
  func play() -> Bool
  func onFinished(_ completion: @escaping @Sendable () -> Void)
}

extension RecordingSoundPlayback {
  var outputUID: String? { nil }
  func bind(to uid: String) -> Bool { false }
  // Synchronous test players finish as soon as play() returns.
  func onFinished(_ completion: @escaping @Sendable () -> Void) { completion() }
}

// Playback remains on the cue worker. The delegate only signals completion
// through the lock, without touching the player from another actor.
private nonisolated final class CuePlayback: NSObject, RecordingSoundPlayback, AVAudioPlayerDelegate
{
  private let player: AVAudioPlayer
  private let finished = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

  init(_ player: AVAudioPlayer) {
    self.player = player
    super.init()
    player.delegate = self
  }

  var outputUID: String? { player.currentDevice }
  func bind(to uid: String) -> Bool {
    player.currentDevice = uid
    return player.currentDevice == uid
  }
  var isPlaying: Bool { player.isPlaying }
  func play() -> Bool { player.play() }
  func onFinished(_ completion: @escaping @Sendable () -> Void) {
    finished.withLock { $0 = completion }
  }
  func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { finish() }
  func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) { finish() }

  private func finish() {
    let action = finished.withLock { current in
      defer { current = nil }
      return current
    }
    action?()
  }

  deinit { finish() }
}

/// Runs cue WAV loading and `AVAudioPlayer` playback on one serial worker queue
/// off `@MainActor` (#4773) so macOS `AudioQueuePrime` / `SpatializationManager`
/// / `AudioComponentRegister` XPC waits cannot freeze the UI. Lazily caches
/// bundled WAV bytes in memory to avoid repeat bundle/disk I/O while keeping
/// zero audio hardware open when idle.
final class RecordingSoundCuePlayer: Sendable {
  static let shared = RecordingSoundCuePlayer()
  let activity = RecordingCueActivity()

  private struct State {
    var activePlayers: [any RecordingSoundPlayback] = []
    var startedBackends: [ASRBackendType: StartCueTicket] = [:]
    var cachedData: [String: Data] = [:]
  }

  private let queue = DispatchQueue(
    label: "com.enviouswispr.recording-sound-cue",
    qos: .userInitiated
  )
  private let state = OSAllocatedUnfairLock(uncheckedState: State())
  /// #4773: bumped on every real recording start; a preview cue queued under an
  /// older value is dropped before it plays. Its own lock, never `state`: the main
  /// actor bumps it at recording start and must never wait on the worker's player
  /// cleanup (`isPlaying` reads) under `state`.
  private let recordingEpoch = OSAllocatedUnfairLock(initialState: UInt64(0))
  /// #4773: one ticket per backend for its latest start cue, resolved by that
  /// cue's own job the moment `play()` returns or the cue is dropped. The
  /// other-audio hold waits on this ticket, never on queue position, so earlier
  /// cues and player cleanup cannot delay it. Own lock, like `recordingEpoch`.
  private let startTickets = OSAllocatedUnfairLock(
    initialState: [ASRBackendType: StartCueTicket]())
  private let maxCueDelay: Duration
  let cueFinishFallbackDuration: TimeInterval
  private let now: @Sendable () -> ContinuousClock.Instant
  private let loadData: @Sendable (RecordingSoundPairing, RecordingSoundMoment) -> Data?
  private let makePlayer: @Sendable (Data) -> (any RecordingSoundPlayback)?
  private let sleep: @Sendable (Duration) async throws -> Void
  /// Runs an action after a delay (the settle wait's cutoff and deadline timers).
  private let schedule: @Sendable (Duration, @escaping @Sendable () -> Void) -> Void

  init(
    maxCueDelay: Duration = .milliseconds(500),
    cueFinishFallbackDuration: TimeInterval = 2.5,
    now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
    loadData: @escaping @Sendable (RecordingSoundPairing, RecordingSoundMoment) -> Data? =
      RecordingSoundCuePlayer.loadBundledData,
    makePlayer: @escaping @Sendable (Data) -> (any RecordingSoundPlayback)? =
      RecordingSoundCuePlayer.makeAVPlayer,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
    schedule: @escaping @Sendable (Duration, @escaping @Sendable () -> Void) -> Void =
      RecordingSoundCuePlayer.scheduleOnGlobalQueue
  ) {
    self.maxCueDelay = maxCueDelay
    self.cueFinishFallbackDuration = cueFinishFallbackDuration
    self.now = now
    self.loadData = loadData
    self.makePlayer = makePlayer
    self.sleep = sleep
    self.schedule = schedule
  }

  /// #4773: a real recording started. Settings preview cues already queued must
  /// not play into it (the preview's own `isDictationActive` checks only guard
  /// the moment it enqueues).
  func noteRecordingEntered() {
    recordingEpoch.withLock { $0 &+= 1 }
  }

  /// #4773 / #1413: waits until `backend`'s latest start cue has played or been
  /// dropped, then until it has had `cueLength` to finish, so the other-audio
  /// hold never mutes a start cue the worker began late.
  ///
  /// Bounded (Heart & Limbs): a `play()` stuck on the worker must not leave other
  /// audio at full volume for the whole take, so the wait gives up
  /// `maxCueDelay + cueLength` after the cue was queued, and on task
  /// cancellation (the take ended).
  func waitForQueuedStartCue(backend: ASRBackendType, cueLength: Duration) async {
    guard let ticket = startTickets.withLock({ $0[backend] }) else { return }
    // One deadline, measured from when the cue was queued (not from when this
    // wait began): a cue may start at most `maxCueDelay` after enqueue, so by
    // `issuedAt + maxCueDelay + cueLength` it has finished or will never play.
    let deadline = ticket.issuedAt + maxCueDelay + cueLength
    // A private waiter: its deadline or cancellation ends only THIS wait and
    // never resolves the shared ticket, so a cancelled take cannot mark a later
    // take's start cue as dropped.
    let waiter = StartCueWaiter()
    let playedAt: ContinuousClock.Instant? = await withTaskCancellationHandler {
      await withCheckedContinuation { done in
        waiter.install(done)
        ticket.subscribe(waiter)
        // Playback cutoff: a cue not admitted to `play()` by `issuedAt +
        // maxCueDelay` can never start, so there is nothing left to protect.
        schedule(max(ticket.issuedAt + maxCueDelay - now(), .zero)) {
          if !ticket.closeAdmission() { waiter.finish(nil) }
        }
        schedule(max(deadline - now(), .zero)) {
          _ = ticket.closeAdmission()  // never admit a cue after the hold is released
          // A cue that already played but has not yet notified this waiter still
          // counts: deliver its result, not a timeout.
          waiter.finish(ticket.result ?? nil)
        }
      }
    } onCancel: {
      waiter.finish(nil)
    }
    // A cue that only started after the deadline (late callback or late wait)
    // never delays the hold.
    guard let playedAt, playedAt <= deadline, !Task.isCancelled else { return }
    // A cue whose `play()` returned in time gets its full length, even when it
    // started near the deadline (#1413: the start cue stays audible). Worst case
    // is the deadline plus one cue length (about 1 s), and only when `play()`
    // itself is slow; capping here instead would cut the chime short.
    let remaining = playedAt + cueLength - now()
    guard remaining > .zero else { return }
    try? await sleep(remaining)
  }

  @MainActor @discardableResult
  func enqueueStart(
    pairing: RecordingSoundPairing,
    backend: ASRBackendType,
    outputGate: OutputRestoreCueGate? = nil
  ) -> StartCueTicket {
    let enqueuedAt = now()
    let issued = StartCueTicket(issuedAt: enqueuedAt)
    startTickets.withLock { $0[backend] = issued }
    enqueue(
      pairing: pairing, moment: .start, backend: backend, ticket: issued,
      matchingStart: nil, enqueuedAt: enqueuedAt, outputGate: outputGate)
    return issued
  }

  @MainActor @discardableResult
  func enqueueStop(
    pairing: RecordingSoundPairing,
    backend: ASRBackendType,
    matchingStart: StartCueTicket?,
    outputGate: OutputRestoreCueGate? = nil
  ) -> Bool {
    enqueue(
      pairing: pairing, moment: .stop, backend: backend, ticket: nil,
      matchingStart: matchingStart, enqueuedAt: now(), outputGate: outputGate)
    return true
  }

  @MainActor @discardableResult
  func enqueue(
    pairing: RecordingSoundPairing,
    moment: RecordingSoundMoment,
    backend: ASRBackendType?,
    outputGate: OutputRestoreCueGate? = nil
  ) -> Bool {
    let enqueuedAt = now()
    let ticket: StartCueTicket? = {
      guard moment == .start, let backend else { return nil }
      let issued = StartCueTicket(issuedAt: enqueuedAt)
      startTickets.withLock { $0[backend] = issued }
      return issued
    }()
    let matchingStart =
      moment == .stop ? backend.flatMap { backend in startTickets.withLock { $0[backend] } } : nil
    enqueue(
      pairing: pairing, moment: moment, backend: backend, ticket: ticket,
      matchingStart: matchingStart, enqueuedAt: enqueuedAt, outputGate: outputGate)
    return true
  }

  @MainActor private func enqueue(
    pairing: RecordingSoundPairing,
    moment: RecordingSoundMoment,
    backend: ASRBackendType?,
    ticket: StartCueTicket?,
    matchingStart: StartCueTicket?,
    enqueuedAt: ContinuousClock.Instant,
    outputGate: OutputRestoreCueGate?
  ) {
    let cueID = activity.begin()
    let finishedGuard = OSAllocatedUnfairLock(initialState: false)
    let finished: @Sendable () -> Void = { [weak activity] in
      let first = finishedGuard.withLock { done in
        guard !done else { return false }
        done = true
        return true
      }
      guard first else { return }
      Task { @MainActor in activity?.finish(cueID) }
    }
    // Capture epoch at enqueue time: previews drop if a real recording enters,
    // and gated start/stop cues drop if a newer recording replaces the epoch.
    let capturedEpoch = recordingEpoch.withLock { $0 }
    let epochStillValid: @Sendable () -> Bool = { [recordingEpoch] in
      recordingEpoch.withLock { $0 } == capturedEpoch
    }

    let attempt: @Sendable (String?, @escaping @Sendable () -> Bool) -> Void = {
      [self] requiredUID, claim in
      queue.async { [self] in
        func prepare() -> (any RecordingSoundPlayback)? {
          guard now() - enqueuedAt <= maxCueDelay, epochStillValid(),
            let data = resolvedData(pairing, moment), now() - enqueuedAt <= maxCueDelay
          else { return nil }
          return makePlayer(data)
        }
        var bound: (any RecordingSoundPlayback)?
        if let requiredUID {
          // The default may have changed since the probe. Never bypass a
          // reservation without assigning and reading back this exact UID.
          // A stop paired with a still-deferred start must wait with it.
          if let matchingStart, matchingStart.result == nil { return }
          guard let candidate = prepare() else {
            if now() - enqueuedAt > maxCueDelay || !epochStillValid() {
              if claim() {
                ticket?.resolve(nil)
                finished()
              }
            }
            return
          }
          guard candidate.bind(to: requiredUID), candidate.outputUID == requiredUID else { return }
          bound = candidate
        }
        guard claim() else { return }
        let shouldAttempt = state.withLockUnchecked { s -> Bool in
          guard let backend else { return true }
          switch moment {
          case .start:
            s.startedBackends.removeValue(forKey: backend)
            return true
          case .stop:
            guard let matchingStart, let started = s.startedBackends[backend],
              started === matchingStart
            else { return false }
            s.startedBackends.removeValue(forKey: backend)
            return true
          }
        }
        guard
          shouldAttempt,
          let player = bound ?? prepare(),
          now() - enqueuedAt <= maxCueDelay,
          epochStillValid(),
          // #4773: admission is atomic with the waiter's playback cutoff, so a cue
          // either starts in time (and the hold waits it out) or never starts.
          ticket?.admit(at: now(), maxCueDelay: maxCueDelay) ?? true
        else {
          ticket?.resolve(nil)
          finished()
          return
        }
        player.onFinished(finished)
        guard player.play() else {
          ticket?.resolve(nil)
          finished()
          return
        }
        queue.asyncAfter(deadline: .now() + cueFinishFallbackDuration) {
          finished()
        }
        ticket?.resolve(now())
        if let uid = requiredUID ?? player.outputUID {
          Task { @MainActor [activity] in activity.playing(cueID, on: uid) }
        }
        // `AVAudioPlayer.play()` is asynchronous; retain until a later cue prunes
        // finished players and record exact started ticket only after `play()` succeeds.
        state.withLockUnchecked { s in
          s.activePlayers.removeAll { !$0.isPlaying }
          s.activePlayers.append(player)
          if moment == .start, let backend, let ticket {
            s.startedBackends[backend] = ticket
          }
        }
      }
    }

    let cancel: @Sendable () -> Void = {
      if ticket?.closeAdmission() != true { ticket?.resolve(nil) }
      finished()
    }
    // Register on the single replaceable restore slot synchronously. Only
    // the surviving cue asks which output it will use, at actual submission.
    let ready: @MainActor @Sendable () -> Void = { [activity] in
      activity.submit(.init(id: cueID, attempt: attempt, onCancel: cancel))
    }
    if let outputGate {
      outputGate.onRestore(submit: ready, cancel: cancel)
    } else {
      ready()
    }
  }

  private func resolvedData(
    _ pairing: RecordingSoundPairing,
    _ moment: RecordingSoundMoment
  ) -> Data? {
    let key = "\(pairing.rawValue)_\(moment.rawValue)"
    if let cached = state.withLockUnchecked({ $0.cachedData[key] }) {
      return cached
    }
    guard let loaded = loadData(pairing, moment) else { return nil }
    state.withLockUnchecked { $0.cachedData[key] = loaded }
    return loaded
  }

  private static func loadBundledData(
    pairing: RecordingSoundPairing,
    moment: RecordingSoundMoment
  ) -> Data? {
    let key = "\(pairing.rawValue)_\(moment.rawValue)"
    guard let url = Bundle.module.url(forResource: key, withExtension: "wav") else { return nil }
    return try? Data(contentsOf: url)
  }

  private static func scheduleOnGlobalQueue(
    _ delay: Duration, _ action: @escaping @Sendable () -> Void
  ) {
    DispatchQueue.global(qos: .userInitiated).asyncAfter(
      deadline: .now() + dispatchInterval(delay), execute: action)
  }

  private static func dispatchInterval(_ duration: Duration) -> DispatchTimeInterval {
    let (seconds, attoseconds) = duration.components
    return .nanoseconds(Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000))
  }

  private static func makeAVPlayer(data: Data) -> (any RecordingSoundPlayback)? {
    guard let player = try? AVAudioPlayer(data: data, fileTypeHint: AVFileType.wav.rawValue)
    else { return nil }
    player.volume = 1.0
    return CuePlayback(player)
  }

  #if DEBUG
    func drainForTesting(timeout: TimeInterval = 2) -> Bool {
      let drained = DispatchSemaphore(value: 0)
      queue.async { drained.signal() }
      return drained.wait(timeout: .now() + timeout) == .success
    }

    func hasStartedBackendForTesting(_ backend: ASRBackendType) -> Bool {
      state.withLockUnchecked { $0.startedBackends[backend] != nil }
    }
  #endif
}

/// #4971: Defers start/stop sound cue playback until an active `OutputVolumeControlling.restore`
/// batch finishes, cancelling pending unsubmitted cues cleanly on replacement, quit, or abandonment.
final class OutputRestoreCueGate: @unchecked Sendable {
  private struct Pending {
    let submit: @MainActor @Sendable () -> Void
    let cancel: @Sendable () -> Void
  }

  private enum Resolution {
    case open
    case released
    case cancelled
  }

  private struct State {
    var pending: Pending?
    var resolution: Resolution = .open
  }

  private let state = OSAllocatedUnfairLock(initialState: State())

  @MainActor func onRestore(
    submit: @escaping @MainActor @Sendable () -> Void,
    cancel: @escaping @Sendable () -> Void
  ) {
    enum Outcome {
      case queued(replaced: Pending?)
      case submitNow
      case cancelNow
    }
    let outcome = state.withLock { s -> Outcome in
      switch s.resolution {
      case .open:
        let replaced = s.pending
        s.pending = Pending(submit: submit, cancel: cancel)
        return .queued(replaced: replaced)
      case .released:
        return .submitNow
      case .cancelled:
        return .cancelNow
      }
    }
    switch outcome {
    case .queued(let replaced):
      replaced?.cancel()
    case .submitNow:
      submit()
    case .cancelNow:
      cancel()
    }
  }

  @MainActor func release() {
    let pending = state.withLock { s -> Pending? in
      guard s.resolution == .open else { return nil }
      s.resolution = .released
      defer { s.pending = nil }
      return s.pending
    }
    pending?.submit()
  }

  func cancelAll() {
    let pending = state.withLock { s -> Pending? in
      guard s.resolution == .open else { return nil }
      s.resolution = .cancelled
      defer { s.pending = nil }
      return s.pending
    }
    pending?.cancel()
  }
}

/// #4773: one start cue's outcome, resolved once by that cue's own job: the time
/// its `play()` returned, or `nil` when it was dropped. Delivered to every
/// subscribed waiter, including one that subscribes after it resolved.
final class StartCueTicket: Sendable {
  private struct Slot: Sendable {
    var result: ContinuousClock.Instant??
    var waiters: [StartCueWaiter] = []
  }

  let issuedAt: ContinuousClock.Instant
  private let slot = OSAllocatedUnfairLock(initialState: Slot())
  private let admission = OSAllocatedUnfairLock(initialState: (admitted: false, closed: false))

  init(issuedAt: ContinuousClock.Instant) {
    self.issuedAt = issuedAt
  }

  /// The worker calls this right before `play()`; false once a waiter's
  /// playback cutoff has closed admission (the cue is then dropped).
  func admit(at now: ContinuousClock.Instant, maxCueDelay: Duration) -> Bool {
    admission.withLock { a in
      // The age check sits inside the lock too, so a worker paused after its
      // last clock check cannot slip past a cutoff whose timer is late.
      guard !a.closed, now - issuedAt <= maxCueDelay else { return false }
      a.admitted = true
      return true
    }
  }

  /// A waiter calls this at its playback cutoff; true when the cue was already
  /// admitted (it may be playing, so keep waiting), false when it never will be.
  func closeAdmission() -> Bool {
    admission.withLock { a in
      a.closed = true
      return a.admitted
    }
  }

  /// The resolved outcome, or nil while the cue's job has not decided yet.
  var result: ContinuousClock.Instant?? { slot.withLock { $0.result } }

  func resolve(_ value: ContinuousClock.Instant?) {
    let waiters = slot.withLock { s -> [StartCueWaiter] in
      guard s.result == nil else { return [] }
      s.result = .some(value)
      defer { s.waiters = [] }
      return s.waiters
    }
    for waiter in waiters { waiter.finish(value) }
  }

  func subscribe(_ waiter: StartCueWaiter) {
    let early = slot.withLock { s -> ContinuousClock.Instant?? in
      if let result = s.result { return .some(result) }
      s.waiters.append(waiter)
      return nil
    }
    if let early { waiter.finish(early) }
  }
}

/// #4773: one wait's continuation, resumed exactly once with the first of: the
/// ticket's result, or `nil` from this wait's deadline or cancellation. A finish
/// that lands before `install` is kept and delivered there.
final class StartCueWaiter: Sendable {
  private struct Slot: Sendable {
    var continuation: CheckedContinuation<ContinuousClock.Instant?, Never>?
    var result: ContinuousClock.Instant??
  }

  private let slot = OSAllocatedUnfairLock(initialState: Slot())

  func install(_ continuation: CheckedContinuation<ContinuousClock.Instant?, Never>) {
    let early = slot.withLock { s -> ContinuousClock.Instant?? in
      if let result = s.result { return .some(result) }
      s.continuation = continuation
      return nil
    }
    if let early { continuation.resume(returning: early) }
  }

  func finish(_ value: ContinuousClock.Instant?) {
    let continuation = slot.withLock { s -> CheckedContinuation<ContinuousClock.Instant?, Never>? in
      guard s.result == nil else { return nil }
      s.result = .some(value)
      defer { s.continuation = nil }
      return s.continuation
    }
    continuation?.resume(returning: value)
  }
}
