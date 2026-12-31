import AVFoundation
import ApplicationServices
import CoreAudio
import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprLivePreview
import EnviousWisprPipeline
import EnviousWisprPostProcessing
import EnviousWisprServices
import EnviousWisprStorage
import Foundation
import Observation
import os

/// What the coordinator needs from a meeting recorder (`MeetingRecorder` in production).
@MainActor
protocol MeetingRecording: AnyObject {
  func start() async throws -> MeetingRecorder.StartResult
  func stop() async -> MeetingRecorder.StopReport
  func stopForQuit(deadline: DispatchTime) -> MeetingRecorder.StopReport
  var boundMicrophoneUID: String? { get }
  var microphoneLevel: Float { get }
  var callSoundLevel: Float { get }
  /// #3973: each recorded chunk for live words (`MeetingRecorder.liveSamples`).
  var liveSamples: MeetingRecorder.LiveSamplesObserver? { get set }
  /// #4013 chunk 13A: the host time the meeting's timeline starts at (`MeetingRecorder.anchor`).
  var anchor: UInt64 { get }
  /// #4248: mute decisions, run on the microphone writer's queue (`MeetingRecorder`).
  func applySilenceStep(_ step: @escaping MeetingSilenceStep)
  func setSilenceClock(_ step: MeetingSilenceStep?)
  func setMicrophoneMuted(_ muted: Bool)
  /// #4248: the microphone writer's counters, for the silenced share (`MeetingRecorder`).
  var microphoneHealth: MeetingTrackWriter.Health? { get }
  /// #4934: CoreAudio daemon restarted; cancels any pending open/reopen and routes through
  /// microphone loss.
  func handleAudioServiceRestarted()
}

extension MeetingRecording {
  func handleAudioServiceRestarted() {}
}

extension MeetingRecorder: MeetingRecording {}

/// What the coordinator needs from a processing pass (`MeetingTranscriptionJob` in production).
@MainActor
protocol MeetingProcessing: AnyObject {
  func run(
    tracks: [MeetingTrackKind: MeetingTrackAudio], microphoneCopy: MeetingMicrophoneCopy,
    language: String?,
    checkpoint access: MeetingTranscriptionJob.CheckpointAccess?,
    missingAudio: [MeetingTrackKind: [MeetingTranscriptionJob.MissingAudio]],
    callSpeakers: MeetingCallSpeakerEvidence,
    onStage: @escaping @MainActor (MeetingTranscriptionJob.Stage) -> Void,
    attempt: MeetingAttemptConfiguration
  ) async throws -> MeetingTranscriptionJob.Result
  func cancel()
  var isEngineResident: Bool { get }
  var isUnitInFlight: Bool { get }
  /// #4052: the pass holds its own separate Parakeet (dictation runs Whisper).
  var isOwnModelResident: Bool { get }
  /// Told true while a unit waits for dictation to finish, false when it goes on.
  var onWaitingForDictation: (@MainActor (Bool) -> Void)? { get set }
}

extension MeetingTranscriptionJob: MeetingProcessing {}

/// The one serial queue every ordinary meeting file operation runs on (#3972 C4a): record
/// writes, creation, listing, audio and folder removal. Off the main actor, and in the order
/// they were asked for, so a later write of a meeting can never be overtaken by an earlier one.
/// The quit path uses `runBounded`, which blocks behind the writes already queued, but never
/// past a deadline; History's Delete All uses `runWithin`, the same wait suspended instead of
/// blocked, so the window keeps working while a meeting write is slow (#4102).
final class MeetingFileWriter: Sendable {
  /// One queue for every meeting file in the process, so even two writers (a test's relaunch)
  /// keep one order. Internal so a test can wait for it to drain.
  static let queue = DispatchQueue(label: "com.enviouswispr.meetings.files", qos: .utility)
  private var queue: DispatchQueue { Self.queue }
  let store: MeetingStore
  private let writeRecord: @Sendable (MeetingStore, MeetingRecord) throws -> Void

  init(
    store: MeetingStore,
    writeRecord: @escaping @Sendable (MeetingStore, MeetingRecord) throws -> Void
  ) {
    self.store = store
    self.writeRecord = writeRecord
  }

  /// Operations enqueued and not yet finished: a relaunch waits for them (R4).
  private let pending = OSAllocatedUnfairLock(initialState: 0)
  var pendingCount: Int { pending.withLock { $0 } }

  enum WriterError: Error, Equatable {
    /// A bounded write withdrawn because its deadline passed before it started.
    case withdrawn
  }

  func run<T: Sendable>(_ work: @escaping @Sendable (MeetingStore) throws -> T) async throws -> T {
    pending.withLock { $0 += 1 }
    return try await withCheckedThrowingContinuation { continuation in
      queue.async { [store, pending] in
        let result = Result { try work(store) }
        pending.withLock { $0 -= 1 }
        continuation.resume(with: result)
      }
    }
  }

  /// How a bounded operation ended for its caller.
  enum BoundedOutcome: Sendable {
    case finished(Result<Void, Error>)
    /// The deadline passed before it started; it was withdrawn and never runs.
    case withdrawn
    /// The deadline passed while it ran; `late` receives its result exactly once.
    case stillRunning
  }

  /// Where a bounded operation's deadline is judged (#4102): its own queue, never the writer
  /// queue (which may be running the very write being timed) and never the main actor.
  private static let deadlineQueue = DispatchQueue(
    label: "com.enviouswispr.meetings.deadlines", qos: .utility)

  /// The stages of one bounded operation. The waiting caller (`runBounded`) and the suspending
  /// caller (`runWithin`) share it, so both withdraw, abandon and report late the same way.
  /// Internal, not private, so a test can drive the deadline against completion in either order.
  final class BoundedOperation: Sendable {
    enum Stage {
      case queued, running, withdrawn, runningAbandoned
      case done(Result<Void, Error>)
    }
    private let stage = OSAllocatedUnfairLock<Stage>(initialState: .queued)

    /// Runs on the writer queue. A withdrawn operation never runs `work`. One that finishes
    /// while its caller still waits calls `inTime`; one whose caller gave up reports to `late`.
    /// `pending` drops once either way, when this block is done.
    func execute(
      store: MeetingStore, pending: OSAllocatedUnfairLock<Int>,
      _ work: @Sendable (MeetingStore) throws -> Void, inTime: () -> Void,
      late: @Sendable (Result<Void, Error>) -> Void
    ) {
      let proceed = stage.withLock { current -> Bool in
        guard case .queued = current else { return false }
        current = .running
        return true
      }
      guard proceed else {
        pending.withLock { $0 -= 1 }
        return
      }
      let result = Result { try work(store) }
      let reportLate = stage.withLock { current -> Bool in
        if case .runningAbandoned = current { return true }
        current = .done(result)
        return false
      }
      pending.withLock { $0 -= 1 }
      if reportLate { late(result) } else { inTime() }
    }

    /// The result, once the operation finished while its caller still waited.
    var finishedResult: Result<Void, Error>? {
      if case .done(let result) = stage.withLock({ $0 }) { return result }
      return nil
    }

    /// The deadline passed: withdraw a queued operation, abandon a running one, or answer the
    /// result of one that finished just as the wait gave up.
    func deadlinePassed() -> BoundedOutcome {
      stage.withLock { current -> BoundedOutcome in
        switch current {
        case .queued:
          current = .withdrawn
          return .withdrawn
        case .running:
          current = .runningAbandoned
          return .stillRunning
        case .done(let result):
          // Finished just as the wait gave up.
          return .finished(result)
        case .withdrawn, .runningAbandoned:
          return .stillRunning
        }
      }
    }
  }

  /// Runs `work` after everything already queued, waiting for it no later than `deadline`
  /// (quit, which cannot suspend). Never an unbounded join: a stalled earlier write cannot hold
  /// the caller. An operation not started by the deadline is withdrawn; one already running
  /// reports its result to `late` when it ends.
  func runBounded(
    until deadline: DispatchTime, _ work: @escaping @Sendable (MeetingStore) throws -> Void,
    late: @escaping @Sendable (Result<Void, Error>) -> Void
  ) -> BoundedOutcome {
    let operation = BoundedOperation()
    let done = DispatchSemaphore(value: 0)
    pending.withLock { $0 += 1 }
    queue.async { [store, pending] in
      operation.execute(store: store, pending: pending, work, inTime: { done.signal() }, late: late)
    }
    if done.wait(timeout: deadline) == .success, let result = operation.finishedResult {
      return .finished(result)
    }
    return operation.deadlinePassed()
  }

  /// `runBounded` for a caller that may suspend (#4102, History's Delete All): the same queue,
  /// the same stages and the same deadline, but the caller is resumed rather than blocked, so
  /// the main actor keeps running while a meeting write is slow. The deadline is judged on its
  /// own queue, so it answers even while the writer queue is still busy. Resumed exactly once:
  /// `answered` lets only the first of the two answers through.
  ///
  /// An unsafe continuation on purpose (#3925): `withCheckedContinuation` in this `-O` module
  /// crashed the `-Onone` Release test lane in `TranscriptCoordinator.Receipt` (PR #4095).
  func runWithin(
    until deadline: DispatchTime, _ work: @escaping @Sendable (MeetingStore) throws -> Void,
    late: @escaping @Sendable (Result<Void, Error>) -> Void
  ) async -> BoundedOutcome {
    let operation = BoundedOperation()
    pending.withLock { $0 += 1 }
    return await withUnsafeContinuation {
      (continuation: UnsafeContinuation<BoundedOutcome, Never>) in
      let answered = OSAllocatedUnfairLock(initialState: false)
      let answer: @Sendable (BoundedOutcome) -> Void = { outcome in
        let first = answered.withLock { done -> Bool in
          guard !done else { return false }
          done = true
          return true
        }
        if first { continuation.resume(returning: outcome) }
      }
      queue.async { [store, pending] in
        operation.execute(
          store: store, pending: pending, work,
          inTime: { if let result = operation.finishedResult { answer(.finished(result)) } },
          late: late)
      }
      Self.deadlineQueue.asyncAfter(deadline: deadline) { answer(operation.deadlinePassed()) }
    }
  }

  func save(_ record: MeetingRecord) async throws {
    let write = writeRecord
    try await run { try write($0, record) }
  }

  func saveBounded(
    _ record: MeetingRecord, until deadline: DispatchTime,
    late: @escaping @Sendable (Result<Void, Error>) -> Void
  ) -> BoundedOutcome {
    let write = writeRecord
    return runBounded(until: deadline, { try write($0, record) }, late: late)
  }

  /// #4013: saves the meeting's call-speaker evidence on this queue, so it lands in order with
  /// the record writes and deletions around it; `saveCallSpeakers` refuses a meeting deleted or
  /// without audio by then.
  func saveCallSpeakers(_ log: CallSpeakerLog, meeting id: UUID) async throws {
    try await run { try $0.saveCallSpeakers(log, meeting: id) }
  }

  /// #4013: the meeting's call-speaker evidence, read on this queue after every write before it.
  func loadCallSpeakers(meeting id: UUID) async throws -> MeetingStore.CallSpeakersLoad {
    try await run { $0.loadCallSpeakers(meeting: id) }
  }

  /// `saveBounded` for a caller that may suspend (#4102).
  func saveWithin(
    _ record: MeetingRecord, until deadline: DispatchTime,
    late: @escaping @Sendable (Result<Void, Error>) -> Void
  ) async -> BoundedOutcome {
    let write = writeRecord
    return await runWithin(until: deadline, { try write($0, record) }, late: late)
  }
}

/// Owns EnviousMeet's meetings for the app's lifetime (#3972 §3.3, R3, R4, R12, R15, R18, R19):
/// recording state, one serial processing queue, launch recovery, deletion and quit.
///
/// **One owner, one of each.** At most one recorder and one processing pass exist; repeated
/// calls never create a second of either. Every step after an await re-checks that the
/// meeting it started for is still the current one (`startGeneration`, `isStillOwned`), so a
/// late result or callback is dropped, never applied.
///
/// **Two copies, one truth.** `live` is each meeting's latest intended state: every change is
/// built on it and written through `MeetingFileWriter`, and a step that resumes after an await
/// reads the meeting again from `live`, never a copy it held across the await, so a rename, a
/// deletion mark or another step's change in between is kept. `records` is what is on disk:
/// `meetings` and `record(id:)` show it, so nothing (ready included) is visible before its
/// write succeeded.
///
/// **Durable order.** A finished pass saves the History row, then `meeting.json` as ready, then
/// clears the pass's checkpoint; a failure at either save keeps the checkpoint, so Retry
/// resumes. Deletion persists its marker, cancels the pass and awaits its end (which drains any
/// checkpoint save), removes the History row, then the folder.
@MainActor
@Observable
final class MeetingCoordinator {
  /// #3147: the shared now-playing owner. A meeting's players stop before its audio or folder
  /// is removed, so nothing plays from a deleted file. Wired by the composition root.
  @ObservationIgnored var playbackArbiter: PlaybackArbiter?

  struct Dependencies {
    var store: MeetingStore
    var makeRecorder:
      @MainActor (
        MeetingRecorder.Configuration, @escaping MeetingRecorder.SegmentHandler,
        @escaping MeetingRecorder.FailureHandler
      ) -> MeetingRecording
    /// #3973 C3: builds a pass that decodes with the resolved engine.
    var makeJob: @MainActor (MeetingEngineResolution) -> MeetingProcessing
    /// #3973 C3, #4578: the engine a pass of an attempt that asked for `engine` runs on,
    /// decided from current availability without downloading: the requested one when it is
    /// ready and knows the attempt's language, else another downloaded one with the reason; nil
    /// when no speech engine is downloaded. Never reads Settings.
    var resolveEngine:
      @MainActor (_ attempt: MeetingAttemptConfiguration) async -> MeetingEngineResolution? = {
        MeetingEngineResolution(
          engine: $0.requestedEngine, effectiveLanguage: $0.requestedEffectiveLanguage)
      }
    /// #3973 C3: whether `engine` can decode `language` (a code). A language it cannot is asked
    /// as Auto (`MeetingAttemptConfiguration`).
    var engineSupportsLanguage: @Sendable (MeetingEngineChoice, String) -> Bool = { _, _ in true }
    /// Live words while a meeting records (#3973): nil shows none.
    var liveWords: MeetingLiveWords?
    /// The meeting transcript's language (`meetingLanguageMode`, decision 16), read once per
    /// Start and stored on the record (#4105). Live words never read it; they have their own
    /// engine and language (`MeetingLiveWordsChoice`).
    var meetingLanguage: @MainActor () -> LanguageMode = { .auto }
    /// #3973 C3: the final transcript's engine (`meetingTranscriptEngine`), read once per Start
    /// beside the language.
    var meetingTranscriptEngine: @MainActor () -> MeetingEngineChoice = { .parakeet }
    /// #3973 C3: whether `engine`'s model is ready now, for the Transcribe again menu (the pass
    /// checks again and falls back when it is gone by then).
    var isEngineReady: @MainActor (MeetingEngineChoice) -> Bool = { $0 == .parakeet }
    /// Custom Words for live and finished transcripts, read once per recording or fresh retry.
    var liveVocabulary: @MainActor () -> LivePreviewVocabulary = {
      LivePreviewVocabulary(lookups: nil, contextualPhrases: [], dictionaryEnabled: false)
    }
    /// The meeting's microphone choice at Start: dictation's input setting (nil = Auto) and
    /// its channel preferences.
    var microphoneSelection: @MainActor () -> (uid: String?, channels: [String: Int])
    var captureCallSound: @MainActor () -> Bool
    var microphoneAuthorized: @MainActor () -> Bool
    /// Ends a dictation's output hold and waits for media to settle; false when it did not
    /// settle in time (R28).
    var settleDictationHold: @MainActor () async -> Bool
    /// Free space for important use on the meetings volume, read fresh off the main thread
    /// (#4893: the macOS query can stall for seconds). Nil when it could not be read.
    var freeDiskBytes: @MainActor () async -> Int64?
    /// The latest such reading already taken, without a new read; nil when none.
    var cachedFreeDiskBytes: @MainActor () -> Int64?
    /// The calendar event a meeting starting at this time matches, from the user's calendar
    /// (#4017 R5, R11; #4286): its title names the meeting, its invited people become the
    /// meeting's facts. Nil when the setting is off, access is missing, nothing matches or the
    /// bounded lookup gave up. It must return within its own bound and never throw.
    var meetingCalendarAtStart: @MainActor (Date) async -> CalendarEventSnapshot? = { _ in nil }
    /// #4012: whether a detected Start is still wanted (detection and its app still on, the
    /// call still going), asked after the waits and before anything is created.
    var detectedStartWanted: @MainActor () async -> Bool = { true }
    /// Saves the meeting's History row durably, its disk work off the main actor; throws when
    /// it could not. #4013 chunk 12B: with the naming pass that proposed the row's automatic
    /// names, returns the reconciled row and what naming achieved in it.
    var saveTranscript:
      @MainActor (Transcript, SpeakerNamingPass?) async throws -> (
        row: Transcript, naming: SpeakerNamingSummary?
      )
    /// Settles (writes or removes) a meeting's `.timings/<rowID>.json` sidecar inside History's
    /// serialized queue under the shared transcript-root lock (#5044).
    var settleTranscriptTiming:
      @MainActor (UUID, UUID?, TranscriptTimingSidecar?) async throws -> Void = { _, _, _ in }
    /// Best-effort durable timing journal fallback when a commit receipt drops timing so text can
    /// save under tight disk pressure (#5044).
    var savePendingTranscriptTiming:
      @MainActor (UUID, UUID, UUID?, TranscriptTimingSidecar?) async -> Void = { _, _, _, _ in }
    /// Releases the in-flight journal lock once a meeting commit finishes publishing or aborts (#5044).
    var releasePendingTranscriptTimingLock: @MainActor (UUID, UUID?) async -> Void = { _, _ in }
    /// Discards an optional pending timing journal and lock so text-only commit fallback can reclaim
    /// every remaining byte under out-of-space pressure (#5044).
    var discardPendingTranscriptTiming: @MainActor (UUID, UUID?) async -> Void = { _, _ in }
    /// Reports whether a `.pending` timing recovery journal for `(rowID, attemptID)` already exists
    /// on disk before this commit writes another copy (#5044).
    var hasPendingTranscriptTimingJournal: @MainActor (UUID, UUID?) async -> Bool = { _, _ in false
    }
    /// Retries any durable pending timing journal for a meeting row whose commit receipt omitted
    /// candidate timing (#5044).
    var retryPendingTranscriptTiming: @MainActor (UUID) async -> Void = { _ in }
    var correctTranscript:
      @MainActor (
        Transcript, WordCorrector.Lookups, @escaping @MainActor () -> Bool,
        @escaping @MainActor (Bool) -> Void
      ) async -> Void = { _, _, _, _ in }
    /// #3973 C2: the History row as its file holds it, read in History's command order. Nil
    /// when there is no file; throws when it cannot be read.
    var durableHistoryRow: @MainActor (UUID) async throws -> Transcript? = { _ in nil }
    var removeTranscriptRow: @MainActor (UUID) async throws -> Void
    /// The History rows that name this meeting, for a row whose meeting record is gone.
    var meetingRowIDs: @MainActor (UUID) async throws -> [UUID] = { _ in [] }
    var emitEnded: @MainActor (MeetingEndedTelemetry) -> Void
    var log: @MainActor (String) -> Void
    /// Called whenever recording or processing work starts or ends, so admission elsewhere
    /// (dictation's Ultra activation) is offered again.
    var workChanged: @MainActor () -> Void = {}
    /// Dictation is idle (the same fact meeting work admits on), so a wait can be told apart
    /// from a wait for a meeting summary.
    var isDictationIdle: @MainActor () -> Bool = { true }
    /// #4013 13B: which single call is live now, for every recording's speaker session
    /// (`CallSourceDiscovery`). Nil: no speaker capture.
    var callSources: (any CallSpeakerSources)?
    /// #4013 chunk 13A: the speaker rules in force now and the bundled ones, read without the
    /// network; frozen at recording start. Nil: no speaker capture for this recording.
    var talkerRules: @MainActor () async -> (selected: TalkerRulesSnapshot, bundled: TalkerRules)? =
      { nil }
    /// #4248, #4013 reading resilience §3.5: the self-mute rules in force now, read without the
    /// network (`RemoteRules.mute.current()`); frozen at recording start for its capture
    /// protection and mute reading. The default follows no button, so the microphone stays live.
    var muteRules: @MainActor () async -> CallMuteRules = { .empty }
    /// #4350: the Zoom app's words in every installed Zoom language (`ZoomLabelsStore`), read
    /// from Zoom's own files off the main actor; frozen at recording start inside the mute rules
    /// (`CallMuteRules.withZoomLabels`). The default is the English floor.
    var zoomLabels: @MainActor () async -> ZoomLabels = { .builtIn }
    /// #4013 chunk 13A: whether this app may read other apps through Accessibility.
    var isAccessibilityTrusted: @Sendable () -> Bool = { AXIsProcessTrusted() }
    /// #4013 chunk 13A: one bounded copy of a call app (run off the main actor), keeping every
    /// read on `protectedRoles` (the recording's mute-rule roles) strict (reading resilience
    /// §3.1).
    var captureCallApp: @Sendable (CallSpeakerTarget, CallAppFamily, Set<String>) -> CallAXCapture =
      { target, family, protectedRoles in
        CallSpeakerCapture.live(
          pid: target.pid,
          bounds: CallSpeakerSurfaceChoice.captureBounds(rule: target.rule),
          policy: CallSpeakerSurfaceChoice.capturePolicy(family: family, rule: target.rule),
          protectedRoles: protectedRoles, opensWebContent: target.rule == .callApp(.teams),
          keepPage: { CallSpeakerSurfaceChoice.keepsPage($0, family: family, rule: target.rule) })
      }
    /// #4356: the Zoom self probe (opens Zoom's Participants panel, reads the `(me)` row, closes
    /// it), run on the speaker lane, keeping `protectedRoles` strict like `captureCallApp`.
    /// #4350 §16: `labels` are the recording's frozen Zoom words.
    var selfProbe:
      @Sendable (CallSpeakerTarget, Set<String>, ZoomLabels, () -> Bool) -> ZoomSelfProbe.Result =
        { target, protectedRoles, labels, shouldStop in
          ZoomSelfProbe.live(
            pid: target.pid, protectedRoles: protectedRoles, labels: labels,
            shouldStop: shouldStop)
        }
    /// #4013 chunk 13A: where speaker copies run; the app shares one, a test makes its own.
    var speakerCaptureLane: CallSpeakerObserver.Lane = .shared
    /// #4248: whether "Leave my voice out when I'm muted" is on (`meetingFollowsCallMute`); the
    /// settings change route calls `muteFollowingChanged()` when it changes.
    var muteFollowingEnabled: @MainActor () -> Bool = { true }
    /// #4248: the host clock mute changes are stamped with.
    var hostTime: @Sendable () -> UInt64 = { mach_absolute_time() }
    /// #4013 13B: the speaker session's timing (tests shorten it).
    var speakerSessionTiming: (tick: Duration, settle: Duration, observerTick: Duration) = (
      .milliseconds(500), .seconds(2), .milliseconds(500)
    )
    var beginActivity: @MainActor () -> NSObjectProtocol? = {
      ProcessInfo.processInfo.beginActivity(
        options: [.idleSystemSleepDisabled, .userInitiated], reason: "Recording a meeting")
    }
    var endActivity: @MainActor (NSObjectProtocol) -> Void = {
      ProcessInfo.processInfo.endActivity($0)
    }
    /// Track recovery, run off the main actor by the coordinator. #3147 PR4B: with the meeting's
    /// committed compacted inventory, recovery reads that inventory alone (identities compared
    /// with the store's one definition).
    var recoverFolder: @Sendable (URL, MeetingCompressedInventory?) -> MeetingTrackRecovery.Report =
      {
        MeetingTrackRecovery.recover(
          folder: $0, inventory: $1, identity: MeetingStore.audioFileIdentity(at:))
      }
    /// The pass's checkpoint write (a durable file write), run off the main actor by the job.
    var saveCheckpoint:
      @Sendable (MeetingProcessingCheckpointStore, MeetingProcessingCheckpoint) throws -> Void = {
        try $0.save($1)
      }
    /// #3973 C2: the commit receipt's write, run on `MeetingFileWriter`'s queue.
    var writeCommitReceipt: @Sendable (MeetingStore, MeetingTranscriptReplacement) throws -> Void =
      {
        try $0.saveTranscriptReplacement($1)
      }
    /// Companion timing payload beside `transcript-replacement.json`, written/cleared on
    /// `MeetingFileWriter`'s queue so low-disk retry can reclaim timing bytes separately (#5044).
    var writeCommitTiming:
      @Sendable (MeetingStore, MeetingTranscriptReplacementTiming) throws -> Void = {
        try $0.saveTranscriptReplacementTiming($1)
      }
    /// Previous-generation companion timing write on `MeetingFileWriter`'s queue (#5044).
    var writeCommitPreviousTiming:
      @Sendable (MeetingStore, MeetingTranscriptReplacementTiming) throws -> Void = {
        try $0.saveTranscriptReplacementPreviousTiming($1)
      }
    /// One `meeting.json` write, run on `MeetingFileWriter`'s queue.
    var writeRecord: @Sendable (MeetingStore, MeetingRecord) throws -> Void = { try $0.save($1) }
    /// The wait between the last notes change and its save (#3972 R46).
    var notesDebounce: @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(1)) }
    /// Notifies call detection when `phase` transitions so its presentation clock can arm or park.
    var onPhaseChange: @MainActor () -> Void = {}
    /// Bounded off-main microphone authorization check; nil falls back to cached `microphoneAuthorized`.
    var checkMicrophone: (@MainActor () async -> PermissionQueryOutcome<AVAuthorizationStatus>)? =
      nil
    /// Whether EnviousMeet setup is currently complete; checked after `checkMicrophone` awaits.
    var isSetUp: (@MainActor () -> Bool)? = nil
  }

  // MARK: - Observable state

  enum Phase: Equatable {
    case idle
    case starting
    case recording(meetingID: UUID, startedAt: Date)
    case stopping(meetingID: UUID)
  }

  enum Notice: Equatable {
    case microphoneDenied
    case microphoneUnavailable
    /// #4601: the microphone did not answer when the meeting started (narrator-owned sentence
    /// with a "How to fix" help button).
    case microphoneNotResponding
    case finishDictationFirst
    case lowDisk
    case stoppedLowDisk
    case recordingStoppedFileError
    case callSoundUnavailable
    case callSoundFailed
    /// A meeting's state could not be saved; the last saved state stands.
    case storageFailed
  }

  struct Processing: Equatable {
    let meetingID: UUID
    var stage: MeetingTranscriptionJob.Stage?
    /// The pass is waiting for a dictation to finish (it never runs beside one).
    var waitingForDictation = false
  }

  private(set) var phase: Phase = .idle {
    didSet {
      guard phase != oldValue else { return }
      deps.onPhaseChange()
    }
  }
  /// Every meeting, newest first: `records`, published.
  private(set) var meetings: [MeetingRecord] = []
  private(set) var newerFormatMeetings: [MeetingRecord.Header] = []
  private(set) var processing: Processing?
  /// The queue stopped because the disk was almost full: queued meetings wait for space, and
  /// Transcribe again restarts the queue once the user freed some (whole-diff review r1 F3).
  private(set) var queueWaitsForSpace = false
  private(set) var notice: Notice?
  private(set) var callSoundStatus: MeetingTrackStatus?
  /// #4124: the starting meeting's call-sound track failed before Start applied the recorder's
  /// result. Kept apart from the live record, which a failed save rolls back.
  @ObservationIgnored private var callSoundFailedWhileStarting = false
  /// The microphone the current recording actually bound.
  private(set) var boundMicrophoneUID: String?
  /// Live words of the meeting recording now, kept after Stop until its transcript is ready
  /// (#3973). Nil without live words.
  var liveTranscript: MeetingLiveWords.Transcript? { deps.liveWords?.transcript }
  /// The live-words owner, for the DEBUG door's engine report and override.
  var liveWords: MeetingLiveWords? { deps.liveWords }

  // MARK: - Private state

  private let deps: Dependencies
  private let writer: MeetingFileWriter
  #if DEBUG
    @ObservationIgnored private var importingFixture = false
  #endif
  /// Each meeting's notes and summary (#3972 R46): drafts, debounce and their file writes.
  let documents: MeetingDocumentsOwner
  /// Writes each ready meeting's summary (#3972 R39). Set by `MeetingWiring`; nil writes none.
  var summaries: MeetingSummaryOwner?
  /// #3147 PR4A (D5): checks the summary links History shows. Set by `MeetingWiring`; nil
  /// shows none.
  var summaryReferences: (any MeetingSummaryReferencing)?
  /// #5652: sends meeting notes to the user's notes apps. Set by `MeetingWiring`; nil sends none.
  var noteSender: MeetingNoteSender?
  /// #5652: what may go without a click, and the suggested client. Set by `MeetingWiring`.
  var sendRules: MeetingSendRules?
  /// #5652: the documents of every saved meeting were read, so the user's own mail domains are
  /// complete. False while a scan reads more, and while the meetings cannot be listed.
  private(set) var hasReadEveryMeeting = false
  @ObservationIgnored private var openDocumentScans = 0
  /// #5652: counts the saves of each meeting's call log in this session.
  private(set) var callLogVersions: [UUID: Int] = [:]
  /// #5652: what was sent where, on the queue of all meeting files.
  var noteRecords: MeetingNoteRecords { MeetingNoteRecords(writer: writer) }

  /// The final pass waits for a meeting summary call, not for dictation (R50).
  var passWaitsOnSummary: Bool {
    (summaries?.localSummaryCallRunning ?? false) && deps.isDictationIdle()
  }

  /// A final pass runs, or the queue is draining runnable meetings: a local summary call waits
  /// for it (R50: final first). Derived from the queue itself, which skips meetings marked for
  /// deletion, being deleted or still closing and stops on low disk, so a meeting the queue
  /// cannot run never holds summaries back.
  var hasFinalPassWork: Bool { processing != nil || queueTask != nil }
  /// #4105: a meeting is starting, recording, stopping, or its final pass runs or is draining
  /// the queue. A live words download is refused meanwhile (`MeetingDownloadAdmission`).
  var isMeetingActive: Bool { phase != .idle || hasFinalPassWork }
  /// #4008 F11: the owner of each meeting's two copies and of every record write.
  @ObservationIgnored private lazy var persistence = MeetingRecordPersistence(
    writer: writer,
    events: .init(
      published: { [weak self] in self?.publish() },
      failed: { [weak self] error in
        self?.deps.log("meeting save failed error=\(type(of: error))")
        self?.notice = .storageFailed
      },
      stillRunning: { [weak self] in self?.deps.log("meeting save still running at its deadline") },
      settled: { [weak self] id, before in self?.recordSettled(id, before: before) }
    ))
  /// Each meeting as last written successfully: what `meetings` and `record(id:)` show, so a
  /// lifecycle step is visible only once it is durable.
  private var records: [UUID: MeetingRecord] { persistence.records }
  /// Each meeting's latest intended state: what every next change is built on (a pending write
  /// included), so two steps in flight never lose each other's change.
  private var live: [UUID: MeetingRecord] { persistence.live }
  /// #4118: each recording meeting's segment list, kept in memory until Stop or quit; while it
  /// exists, every save of that meeting writes only its checkpoint.
  @ObservationIgnored private var segmentSaves: [UUID: MeetingSegmentSaves] = [:]
  private var recorder: MeetingRecording?
  /// The meeting the recorder writes into, from its creation until its Stop or quit finished.
  private var activeMeetingID: UUID?
  private var activity: NSObjectProtocol?
  private var job: MeetingProcessing?
  private var queueTask: Task<Void, Never>?
  private var quitting = false
  private var launched = false
  private var launchReceiptReplayCompleted = true
  private var launchTask: Task<Void, Never>?
  private var needsRestoredMeetingScan = false
  private var committing = false
  /// #3973 C2: committed transcripts not yet published to History, by meeting. While one is
  /// here History still holds the previous row, which pairs with the receipt's previous facts
  /// (`historyPrevious`). Observable: History redraws when one is published.
  private var unpublishedReceipts: [UUID: MeetingTranscriptReplacement] = [:]
  /// #3973 C2: meetings whose commit receipt is not settled in this session (unpublished, a
  /// ready write that failed, or a receipt this build cannot read). Transcribe again waits for
  /// the next launch's reconciliation rather than write a second receipt over it. Observable:
  /// the detail view's Transcribe again follows it.
  private var unresolvedReceipts: Set<UUID> = []
  private enum PendingTimingSource: Sendable {
    case sidecar(TranscriptTimingSidecar?)
    case reloadCompanion(candidateTimingOmitted: Bool)
  }

  private struct PendingTimingSettlement: Sendable {
    let rowID: UUID
    let attemptID: UUID
    let receiptCandidateGeneration: UUID
    let source: PendingTimingSource
  }

  /// Meetings whose durable committed row is published while companion subtitle timing settlement
  /// is still pending (`transcript-replacement.json` kept for crash recovery until retried) (#5044).
  private var timingOnlyPendingReceipts: [UUID: PendingTimingSettlement] = [:]
  /// #3973 C2: meetings whose failed ready write is being read back, with the edits waiting.
  @ObservationIgnored private var settlingCommits: [UUID: [CheckedContinuation<Void, Never>]] = [:]
  /// #3973 C2: meetings whose failed ready write could not be read back: whether it landed is
  /// unknown for this session, so no edit writes their record until the next launch decides
  /// (rename, AI title and Delete audio refuse; Transcribe again waits on `unresolvedReceipts`;
  /// deleting the meeting removes it whatever it holds).
  @ObservationIgnored private var unknownCommits: Set<UUID> = []
  private var deleting: Set<UUID> = []
  private var inFlightPreCommitDeletions: [UUID: Task<Bool, Never>] = [:]
  /// Meetings whose Delete audio is under way, from its guard until its files are gone (#3994):
  /// claimed synchronously, so no pass can start on audio that is being removed.
  private var removingAudio: Set<UUID> = []
  private var inFlightAudioDeletions: [UUID: Task<Bool, Never>] = [:]
  /// #4799: whether History's Save audio is mixing this meeting's audio now. Retention skips
  /// such a meeting (the next sweep takes it); the user's own deletions still win. Set by the
  /// composition root; the default exports nothing.
  var isExportingAudio: @MainActor (UUID) -> Bool = { _ in false }
  private var startGeneration = 0
  /// Meetings an explicit Transcribe again queued while a drain ran (#4008): each gets one more
  /// opportunity in that drain. Emptied at every selection and when the drain starts and ends.
  @ObservationIgnored private var retriedDuringDrain: Set<UUID> = []
  private var processEndWaiters: [CheckedContinuation<Void, Never>] = []
  /// Open meeting attempts and the facts frozen at their start (#3972 R11). An attempt is one
  /// Start whose meeting exists, one Retry, or a meeting this launch found unfinished; it ends
  /// with exactly one `meeting.ended` row, and is removed then. In memory only: after a
  /// relaunch the facts are unknown (nil), never guessed.
  private var openAttempts: [UUID: AttemptFacts] = [:]

  @ObservationIgnored private var wordSnapshots:
    [UUID: (attemptID: UUID, lookups: WordCorrector.Lookups)] = [:]

  /// The facts of each meeting's last ended attempt, for a Retry of the same recording.
  private var lastAttemptFacts: [UUID: AttemptFacts] = [:]

  /// #5232: meetings that became queue-eligible while launch recovery or a restored-meeting
  /// scan ran; looked at again when it ends.
  private var wakesAfterLaunch: Set<UUID> = []
  /// #5232: meetings whose pass could not save its start. Only a start the user or the app's
  /// lifecycle asked for (Stop, microphone loss, Transcribe again, a new launch) tries them
  /// again, so a disk that fails every write never makes the queue retry on its own.
  private var automaticRetryRefused: Set<UUID> = []

  /// #4013 chunk 12B: ready attempts closed at the ready barrier whose `meeting.ended` row waits
  /// for the History publication's result, so it can report the names actually written. Only
  /// frozen, content-free facts; settled once (`settleEnded`), at the latest at quit.
  private var pendingEnded: [UUID: PendingEnded] = [:]

  /// #4013 chunk 13A: the recording's speaker observer and the meeting it belongs to.
  private var speakerSession: (meetingID: UUID, session: CallSpeakerSession)?
  /// #5466: what a calling site's in-call panel showed while each recording ran: whether any
  /// capture qualified, and the distinct other parties read, in order. Kept on this Mac only.
  private var callerReads: [UUID: CallerReads] = [:]
  struct CallerReads {
    var qualified = false
    var parties: [CallPartyFact] = []
  }
  /// #5466: the most distinct parties one recording keeps as facts.
  static let maximumCallParties = 10
  /// The self-mute rules the recording froze at its start (#4013 reading resilience §3.5); a
  /// session is made only once they are read, so every session of the recording uses them.
  private var speakerMuteRules: (meetingID: UUID, rules: CallMuteRules)?
  /// #4248: the recording's mute follower and the newest state it published.
  private var muteFollow: MuteFollow?
  /// #4248: what the live card shows about the call's mute button; nil while not recording.
  private(set) var muteState: MeetingMuteFollower.State?
  /// #4248: audio the hold had already released when a mute change that would alter it arrived.
  private(set) var muteMissed = MeetingMuteFollower.Missed()
  /// #4248: the call app of the binding `muteState` describes, for the live card's muted line.
  private(set) var muteCallApp: CallAppFamily?
  #if DEBUG
    /// The call app recorded for each binding generation of the current recording.
    var muteCallAppsForTesting: [UInt64: CallAppFamily] { muteFollow?.callApps ?? [:] }
    /// Mute readings the current recording handed to its writer.
    var muteReadingsSentForTesting: Int {
      muteFollow.flatMap { muteCaptureCounts[$0.meetingID]?.delivered } ?? 0
    }
    /// Every snapshot that reached the MainActor, accepted by the fence or not.
    private(set) var muteSnapshotsDeliveredForTesting = 0
  #endif

  private struct MuteFollow {
    let meetingID: UUID
    let gate: MeetingMuteGate
    var fence: MeetingMuteGate.SnapshotFence
    /// Each binding generation's call app, so a snapshot names the call it was decided for.
    var callApps: [UInt64: CallAppFamily] = [:]
  }
  /// #4248: a follower whose recording is stopping, kept until its writer closed so the
  /// `meeting.ended` counts include the `.end` step; the switch is read when following ends.
  private var stoppingMuteFollows: [UUID: (gate: MeetingMuteGate, enabledAtStop: Bool)] = [:]
  /// #4248 timing receipt: each recording's chances to read the mute button, kept until its
  /// gate reports the `.end` decision (after the follower itself was released).
  private var muteCaptureCounts: [UUID: MuteCaptureCounts] = [:]

  struct MuteCaptureCounts: Equatable {
    var started = 0
    var dictationSkip = 0
    var noPermission = 0
    var busySkip = 0
    var staleDrop = 0
    var delivered = 0
  }
  /// Sessions whose final log is not on disk yet: a Stop is saving it, or that save failed.
  /// A quit saves them within its deadline; deleting the meeting drops its own.
  private var unsavedSpeakerSessions: [UUID: CallSpeakerSession] = [:]

  private struct PendingEnded {
    let attemptID: UUID
    let event: FrozenEnded
  }

  /// One attempt's terminal facts, frozen when it closes: everything `meeting.ended` reports
  /// except the naming summary.
  private struct FrozenEnded {
    let outcome: MeetingEndedTelemetry.Outcome
    let facts: AttemptFacts
    let durationSeconds: Double
    let microphoneTrack: MeetingTrackStatus
    let callSoundTrack: MeetingTrackStatus
    let engine: MeetingEngineChoice?
    let speakerCount: Int
    let processingSeconds: Double
    let audioSeconds: Double
    let yieldCount: Int
    let gapCount: Int
    let stoppedEarlyPieces: Int?
    let echoHiddenCount: Int
    let summaryPlan: MeetingEndedTelemetry.SummaryPlan
    let hasNotes: Bool

    func event(speakerNaming: SpeakerNamingSummary?) -> MeetingEndedTelemetry {
      MeetingEndedTelemetry(
        outcome: outcome, entryPoint: facts.entryPoint, durationSeconds: durationSeconds,
        microphoneTrack: microphoneTrack, callSoundTrack: callSoundTrack, engine: engine,
        speakerCount: speakerCount, processingSeconds: processingSeconds,
        audioSeconds: audioSeconds, yieldCount: yieldCount, gapCount: gapCount,
        echoHiddenCount: echoHiddenCount, diskStopped: facts.diskStopped,
        summaryPlan: summaryPlan, hasNotes: hasNotes, callSound: facts.callSound,
        speakerNaming: speakerNaming, muteFollow: facts.muteFollow, provenance: facts.provenance,
        echo: facts.echo, liveSpeakers: facts.liveSpeakers,
        stoppedEarlyPieces: stoppedEarlyPieces, callerRead: facts.callerRead)
    }
  }

  struct AttemptFacts: Equatable {
    var entryPoint: MeetingEntryPoint?
    var diskStopped: Bool?
    /// #4121: the recorder's call-sound summary, frozen at stop; nil when none.
    var callSound: CallSoundSummary?
    /// #4248: the recording's mute following, frozen at stop; nil when none.
    var muteFollow: MuteFollowSummary?
    /// #4355 PR B: what echo cleanup did in the recording, frozen at stop; nil when not known.
    var echo: MeetingEchoSummary?
    /// #4355 PR C: what live speaker labels did, frozen at stop; nil when not known.
    var liveSpeakers: MeetingLiveSpeakerSummary?
    /// #3973 C3: the engine this attempt's pass resolved to, once it did.
    var resolvedEngine: MeetingEngineChoice?
    /// #4249: the stop reason (first accepted stop wins) and the call facts call detection
    /// reported for this recording. Nil until either is known.
    var provenance: MeetingEndedTelemetry.Provenance?
    /// #5466: whether a calling site's panel named the other party, frozen when the speaker
    /// session is released; nil when no capture qualified, and on every later attempt.
    var callerRead: Bool?

    /// The facts a later attempt over the same recording starts from.
    var reopened: AttemptFacts {
      var facts = self
      facts.callerRead = nil
      return facts
    }
  }
  /// Meetings whose files a timed-out close still owns this session (only `stopForQuit` can time
  /// out; a normal stop awaits the physical close). Nothing reads, promotes or removes them
  /// until the next launch.
  private var closeOwned: Set<UUID> = []
  /// Listing, recovery and file reads in flight, on the main actor's books.
  private var fileWorkInFlight = 0

  // MARK: Audio compaction state (#3147 PR4B)

  /// Each meeting's open compaction claim. Withdrawn synchronously by every conflicting ingress
  /// (deletion, Delete audio, Transcribe again, a pass, quit), so a late preparation can never
  /// publish over it.
  private var compactionClaims: [UUID: UUID] = [:]
  /// Compactions running now, by meeting, so a deletion can cancel one and wait for its end
  /// before files go.
  @ObservationIgnored private var compactionWork: [UUID: Task<CompactionAttempt, Never>] = [:]
  /// Committed inventories this session knows; owned by `persistence` so every write carries them.
  private var committedAudio: [UUID: MeetingCompressedInventory] { persistence.committedAudio }
  /// Meetings whose compacted copy is being committed right now: no player is offered for them
  /// (`playbackSource` is nil) and a player the page still holds cannot start
  /// (`PlaybackArbiter.holdStarts`), so playback never starts on the old files and is then
  /// replaced.
  private var publishingCompaction: Set<UUID> = []
  /// The background owner that compacts eligible meetings one at a time; wired by the root.
  @ObservationIgnored var audioCompaction: MeetingAudioCompactionScheduler?
  /// Checkpoint writes running off the main actor right now.
  @ObservationIgnored private let checkpointWrites = OSAllocatedUnfairLock(initialState: 0)

  /// Minimum free space to start or keep recording, and to start a pass.
  static let diskFloorBytes: Int64 = 1_000_000_000
  private static let interruptedAutomaticRetry = "automatic_retry_interrupted"

  init(dependencies: Dependencies) {
    self.deps = dependencies
    let writeRecord = dependencies.writeRecord
    let writer = MeetingFileWriter(
      store: dependencies.store,
      writeRecord: { store, record in
        // #3147 PR4B: a record built before a compaction commit landed never drops the committed
        // inventory now on disk (writes run in order on this queue, so the disk is current).
        try writeRecord(store, MeetingCoordinator.carryingCommittedAudio(record, store: store))
      })
    self.writer = writer
    self.documents = MeetingDocumentsOwner(
      writer: writer,
      dependencies: .init(debounce: dependencies.notesDebounce, log: dependencies.log))
  }

  // MARK: - Queries

  var isRecording: Bool {
    if case .recording = phase { return true }
    return false
  }

  /// True while a meeting is starting, recording or stopping (R10: dictation's output hold
  /// stays off for that whole interval).
  var isCapturing: Bool { phase != .idle }

  /// True while capture, a physical pass unit, file reads, a checkpoint write, a commit, a
  /// deletion or typed notes not yet saved is in progress: a relaunch must wait (R4, R19, R46). A queued meeting alone resumes
  /// after a relaunch.
  var isWorkInFlight: Bool {
    isCapturing || (job?.isUnitInFlight ?? false) || committing
      || !deleting.isEmpty || !removingAudio.isEmpty
      || fileWorkInFlight > 0 || checkpointWrites.withLock { $0 } > 0
      || writer.pendingCount > 0 || documents.hasPendingWork
      || (summaries?.hasWorkInFlight ?? false) || (noteSender?.hasWorkInFlight ?? false)
  }

  /// Live facts of the running pass for diagnostics (#3972 C6a, DEBUG dev control), or nil when
  /// no pass runs. Read-only views of the job's own state; nothing here is a second copy.
  struct PassDiagnostics: Equatable {
    let isUnitInFlight: Bool
    let isEngineResident: Bool
  }

  var passDiagnostics: PassDiagnostics? {
    job.map {
      PassDiagnostics(isUnitInFlight: $0.isUnitInFlight, isEngineResident: $0.isEngineResident)
    }
  }

  /// Whether a timed-out close still owns this meeting's files until the next launch.
  func isCloseOwned(_ meetingID: UUID) -> Bool { closeOwned.contains(meetingID) }

  /// Meeting file operations asked for and not yet finished (read-only; a test waits on it).
  nonisolated var queuedFileOperations: Int { writer.pendingCount }

  /// A meeting's own engine is loaded or a meeting unit is running: dictation's Ultra
  /// activation waits (C3a, C4a).
  /// #4052, #3973 C3: the final pass is transcribing on its own copy of `model`. A switch
  /// of dictation into that model waits until it is released (gate 6d), so two copies
  /// never coexist. Live words run on Apple speech or the Universal engine, never a meeting
  /// final engine.
  func isFinalPassOwnModelResident(_ model: SpeechModelID) -> Bool {
    guard job?.isOwnModelResident == true else { return false }
    return processingResolution?.engine.modelID == model
  }
  /// #3973 C3: the engine the running pass decodes with.
  private var processingResolution: MeetingEngineResolution?

  var isMeetingModelWorkActive: Bool {
    (job?.isEngineResident ?? false) || (job?.isUnitInFlight ?? false)
  }

  /// The meeting as it is on disk (the last successful write).
  func record(id: UUID) -> MeetingRecord? { records[id] }

  func readyMeetingIDsForSummaryResume() -> [UUID] {
    records.values.compactMap { record in
      guard record.state == .ready, !record.deletionRequested,
        unpublishedReceipts[record.id] == nil
      else { return nil }
      return record.id
    }
  }

  /// True once deletion has been requested on either the live intended record (including an
  /// in-flight History Delete All mark) or the durable saved record (#5044).
  func isDeletionRequested(for meetingID: UUID) -> Bool {
    deleting.contains(meetingID)
      || live[meetingID]?.deletionRequested == true
      || records[meetingID]?.deletionRequested == true
  }

  /// Atomic file proof of `meeting.json` on disk for durable cross-instance deletion checks (#5044).
  func meetingRecordFileProof(for meetingID: UUID) -> HistoryCatalog.SourceVersion? {
    try? HistoryCatalog.SourceVersion.read(deps.store.recordURL(for: meetingID))
  }

  /// Reads and verifies `meeting.json` against its pre-read file proof so stale in-memory
  /// `MeetingRecord` caches never approve exports after another instance requested deletion (#5044).
  func verifiedOnDiskMeetingRecord(for meetingID: UUID) -> (
    record: MeetingRecord?, proof: HistoryCatalog.SourceVersion
  )? {
    let url = deps.store.recordURL(for: meetingID)
    guard let before = try? HistoryCatalog.SourceVersion.read(url) else { return nil }
    if before.fingerprint.isEmpty {
      return (nil, before)
    }
    guard let loaded = try? deps.store.load(id: meetingID),
      let after = try? HistoryCatalog.SourceVersion.read(url),
      after == before
    else { return nil }
    return (loaded, after)
  }

  /// What playback may read for this meeting, from the saved record; nil when the meeting is
  /// unknown, keeps no audio, is being deleted, is still recording or saving (its files are
  /// still open), or is held by a timed-out close until the next launch (`closeOwned`). A
  /// meeting being transcribed plays: its files are final.
  func playbackSource(meetingID: UUID) -> MeetingPlaybackSource? {
    guard let record = records[meetingID], record.audioKept, !deleting.contains(meetingID),
      !publishingCompaction.contains(meetingID),
      !closeOwned.contains(meetingID), !record.deletionRequested, record.state != .recording,
      record.state != .stopping,
      // #4118: an interrupted meeting's saved list may be only its recording checkpoint.
      // If automatic recovery stopped, keep playback unavailable until a manual pass rebuilds it.
      !(record.wasInterrupted == true
        && (([.queued, .processing, .interrupted] as [MeetingState]).contains(record.state)
          || (record.state == .failed && record.failureCode == Self.interruptedAutomaticRetry)))
    else { return nil }
    switch phase {
    case .recording(let id, _), .stopping(let id):
      if id == meetingID { return nil }
    case .idle, .starting: break
    }
    return MeetingPlaybackSource(record: record, folder: deps.store.folder(for: meetingID))
  }

  /// #4799: what History's Save audio may mix for this meeting now, or nil. Stricter than
  /// `playbackSource`: also nil while any deletion is intended (History Delete All marks the
  /// live copy before the saved record changes), while the meeting is active (its pass, which
  /// can rebuild the inventory, Delete audio, deletion, a start or a failed-start recovery),
  /// while the launch or restored-meeting scan runs, and when there is nothing to save. One rule
  /// for the card's and the page's menus, and the commit check compares it for equality.
  func audioExportSnapshot(meetingID: UUID) -> MeetingAudioExportSnapshot? {
    guard playbackSource(meetingID: meetingID) != nil, let record = records[meetingID],
      live[meetingID]?.deletionRequested != true, !isActive(meetingID), launchTask == nil,
      record.recordedDurationMs > 0, record.segments.values.contains(where: { !$0.isEmpty })
    else { return nil }
    return MeetingAudioExportSnapshot(
      meetingID: meetingID, segments: record.segments,
      source: MeetingPlaybackSource(record: record, folder: deps.store.folder(for: meetingID)))
  }

  /// #4799: whether this meeting's audio is gone or going, from the owner's live state (a
  /// deletion or Delete All mark, Delete audio, a deletion in progress), so Save audio says
  /// "deleted" even before the saved record changes.
  func isAudioRemovalUnderway(meetingID: UUID) -> Bool {
    guard let record = live[meetingID] else { return true }
    return record.deletionRequested || !record.audioKept || removingAudio.contains(meetingID)
      || deleting.contains(meetingID)
  }

  /// #4013 r3 F3: the participant list saved with the meeting, for the rename suggestions.
  /// Read on the meeting file queue. `nil` when the meeting is unknown, being deleted or losing
  /// its audio (the list goes with the audio), at the start of the read OR when it returns, or
  /// when the file is missing or unusable.
  func callSpeakerEvidence(meetingID: UUID) async -> CallSpeakerEvidence? {
    guard rosterReadable(meetingID) else { return nil }
    #if DEBUG
      rosterReadAdmittedForTesting?()
    #endif
    guard case .usable(let log)? = try? await writer.loadCallSpeakers(meeting: meetingID),
      rosterReadable(meetingID)
    else { return nil }
    return CallSpeakerEvidence(log)
  }

  /// #5652: the names of the other people in the call. Empty when the meeting keeps no list, nil
  /// when its list cannot be read.
  func callNames(meetingID: UUID) async -> [String]? {
    guard rosterReadable(meetingID) else { return [] }
    switch try? await writer.loadCallSpeakers(meeting: meetingID) {
    case .usable(let log):
      let roster = log.combinedRoster
      return roster.names.filter { !roster.selfNames.contains($0) }
    case .absent: return []
    case .unusable, nil: return nil
    }
  }

  /// The latest intended state (`live`) and the open claims, not only what is on disk: a
  /// deletion or Delete audio counts from the moment it starts.
  private func rosterReadable(_ meetingID: UUID) -> Bool {
    guard let record = live[meetingID], record.audioKept, !record.deletionRequested else {
      return false
    }
    return !deleting.contains(meetingID) && !removingAudio.contains(meetingID)
  }

  func dismissNotice() { notice = nil }

  // MARK: - Launch

  /// Lists meetings and recovers any a crash, force quit or quit interrupted (R3, R15). Run
  /// once, after the orphaned dictation hold was restored; the listing runs off the main
  /// actor. Repeatable: a second call changes nothing.
  func launch() {
    guard !launched else { return }
    readSavedMeetings()
  }

  /// A disk reconciliation can discover a restored meeting while this app is open.
  func discoverRestoredMeetings() {
    if launchTask != nil {
      needsRestoredMeetingScan = true
    } else {
      readSavedMeetings()
    }
  }

  private func readSavedMeetings() {
    launched = true
    launchTask = Task { [weak self] in
      guard let self else { return }
      repeat {
        needsRestoredMeetingScan = false
        await recoverAtLaunch()
      } while needsRestoredMeetingScan && !quitting
      // Cleared on every way recovery ends: `canTranscribeAgain` reads it (#4008).
      launchTask = nil
      let wakes = wakesAfterLaunch
      wakesAfterLaunch = []
      for id in wakes { queueMayHaveWork(id) }
    }
  }

  private func recoverAtLaunch() async {
    launchReceiptReplayCompleted = false
    fileWorkInFlight += 1
    let listings: [MeetingStore.Listing]
    do {
      listings = try await writer.run {
        #if DEBUG
          try? $0.removeAbandonedFixtureStaging()
        #endif
        return try $0.loadAll()
      }
    } catch {
      fileWorkInFlight -= 1
      // Never an empty success: the failure is visible.
      deps.log("meeting list unreadable error=\(type(of: error))")
      notice = .storageFailed
      launched = false
      // A transient unavailable source must recover in this same app process. The
      // app's activation and catalog-ready callbacks coalesce through launch().
      return
    }
    if notice == .storageFailed { notice = nil }
    fileWorkInFlight -= 1
    var loaded: [MeetingRecord] = []
    for listing in listings {
      switch listing {
      case .meeting(let record):
        // A meeting started while the listing ran is newer in memory.
        guard live[record.id] == nil else { continue }
        persistence.adopt(record)
        loaded.append(record)
      case .newerFormat(let header):
        if !newerFormatMeetings.contains(where: { $0.id == header.id }) {
          newerFormatMeetings.append(header)
        }
      case .unreadable(let id): deps.log("meeting folder unreadable id=\(id.uuidString)")
      }
    }
    openDocumentScans += 1
    if !loaded.isEmpty { hasReadEveryMeeting = false }
    // #3973 C2: commit receipts are settled before History, the queue, summaries or audio
    // cleanup read these meetings. Committed ones pair History's previous row with its own
    // facts until published below; uncommitted ones are dropped.
    let loadedIDs = loaded.map(\.id)
    let committedReceipts = await reconcileReceipts(loadedIDs)
    publish()
    for receipt in committedReceipts where isStillOwned(receipt.meetingID) {
      _ = await publishCommitted(receipt, atLaunch: true)
    }
    launchReceiptReplayCompleted = true
    // #3973 C2: a meeting whose committed row could not be published keeps its owed summary
    // for the launch that publishes it; resumed now it would find no transcript and drop it.
    let ready = loadedIDs.filter {
      live[$0]?.state == .ready && live[$0]?.deletionRequested != true
        && unpublishedReceipts[$0] == nil
    }
    Task { [weak self] in
      for meetingID in loadedIDs { await self?.documents.load(meetingID) }
      self?.documentScanEnded()
      await self?.summaries?.resumeOwed(readyMeetingIDs: ready)
      await self?.noteSender?.launch(loadedIDs)
    }
    for loadedRecord in loaded {
      let meetingID = loadedRecord.id
      guard !quitting, let current = live[meetingID], meetingID != activeMeetingID else {
        continue
      }
      if current.deletionRequested {
        // Its attempt ended when it was marked, in the session that marked it.
        Task { await delete(meetingID: meetingID) }
        continue
      }
      // An audio deletion an exit or a failure cut short is finished (its record already says
      // the audio is gone).
      if !current.audioKept, current.isWritableByThisBuild {
        await finishAudioDeletion(meetingID)
      } else if current.isWritableByThisBuild {
        // #3147 PR4B: compacted output no committed inventory names (a preparation or commit an
        // exit cut short) is temporary: it goes now. Originals and committed files stay.
        await removeAbandonedCompaction(meetingID)
      }
      guard var record = live[meetingID] else { continue }
      if record.state == .processing {
        // A queued record may have started in this process while the scan was awaiting I/O.
        // Only a pass already processing in the saved snapshot is launch recovery's to resume.
        guard loadedRecord.state == .processing, processing?.meetingID != meetingID,
          isStillOwned(meetingID),
          record.audioKept, !record.deletionRequested,
          !hasUnresolvedTranscriptReceipt(meetingID)
        else { continue }
        if record.didUseAutomaticFinalPassRetry == true {
          record.state = .failed
          record.failureCode = Self.interruptedAutomaticRetry
          await persist(record)
          continue
        }
      }
      if ![.ready, .failed, .notesOnly].contains(record.state) {
        // Unfinished: the same attempt, its start facts unknown after the relaunch.
        openAttempts[meetingID] = openAttempts[meetingID] ?? AttemptFacts()
      }
      switch record.state {
      case .recording, .stopping, .interrupted:
        record.wasInterrupted = true
        record.state = .queued
        if record.endedAt == nil { record.endedAt = Date() }
        await persist(record)
      case .processing:
        // Reserve the retry in the same durable write that makes it visible to the queue.
        record.didUseAutomaticFinalPassRetry = true
        record.state = .queued
        await persist(record)
      case .queued, .ready, .failed, .notesOnly:
        // A notes-only meeting has nothing to transcribe and is never queued (R53).
        continue
      }
    }
    // Keeps refusals (#5232): a failed meeting save can itself make History run the full scan
    // that calls `discoverRestoredMeetings`, so resetting here could retry without end. A new
    // app launch starts with none.
    startQueueIfNeeded()
    if !quitting { audioCompaction?.start() }
  }

  private func documentScanEnded() {
    openDocumentScans -= 1
    if openDocumentScans == 0 { hasReadEveryMeeting = true }
  }

  /// #3973 C2: reads each meeting's commit receipt. A receipt whose candidate the record on disk
  /// committed (the ready barrier passed) is returned for publication; one it did not commit is
  /// removed (nothing was committed; History and the record still agree on the previous
  /// generation). A receipt that cannot be read, or removed, is kept and blocks Transcribe again
  /// for this session. A meeting marked for deletion is left to its deletion.
  private func reconcileReceipts(_ meetingIDs: [UUID]) async -> [MeetingTranscriptReplacement] {
    var committed: [MeetingTranscriptReplacement] = []
    for meetingID in meetingIDs {
      guard let record = live[meetingID], record.isWritableByThisBuild else { continue }
      let loaded: MeetingStore.ReplacementLoad
      do {
        loaded = try await writer.run { $0.loadTranscriptReplacement(meeting: meetingID) }
      } catch {
        loaded = .unusable
      }
      if record.deletionRequested {
        // #5232: a meeting being deleted is not reconciled. If its mark then fails to save and
        // rolls back, a receipt it holds waits for the next launch's reconciliation instead of
        // a pass writing over it; a meeting with no receipt is not held.
        if case .none = loaded {} else { unresolvedReceipts.insert(meetingID) }
        continue
      }
      switch loaded {
      case .none:
        continue
      case .unusable where record.state != .ready:
        // Only the ready write commits a receipt, so a meeting that is not ready committed
        // none: the receipt is dropped like an uncommitted one, unread.
        deps.log("meeting commit receipt unreadable id=\(meetingID.uuidString) committed=false")
        do {
          try await writer.run { try $0.clearTranscriptReplacement(meeting: meetingID) }
        } catch {
          // Kept out of the queue until a launch removes it; the failure is shown.
          deps.log("meeting commit receipt clear failed error=\(type(of: error))")
          unresolvedReceipts.insert(meetingID)
          notice = .storageFailed
        }
      case .unusable:
        deps.log("meeting commit receipt unreadable id=\(meetingID.uuidString)")
        unresolvedReceipts.insert(meetingID)
        notice = .storageFailed
      case .receipt(let receipt):
        if record.committedTranscriptGeneration == receipt.candidate.generation {
          unpublishedReceipts[meetingID] = receipt
          unresolvedReceipts.insert(meetingID)
          committed.append(receipt)
        } else {
          var preservedUnsettledTiming = false
          if let prevGen = record.committedTranscriptGeneration,
            receipt.previous?.generation == prevGen
          {
            let companionLoad =
              (try? await writer.run {
                $0.loadTranscriptReplacementTimingStatus(meeting: meetingID, forGeneration: prevGen)
              }) ?? .unreadable
            let companionSidecar: TranscriptTimingSidecar? =
              if case .sidecar(let loaded) = companionLoad { loaded } else { nil }
            if let prevTiming = (companionSidecar ?? receipt.previousTimingSidecar)?.withAttemptID(
              prevGen)
            {
              do {
                try await deps.settleTranscriptTiming(record.transcriptID, prevGen, prevTiming)
              } catch {
                preservedUnsettledTiming = true
                timingOnlyPendingReceipts[meetingID] = PendingTimingSettlement(
                  rowID: record.transcriptID, attemptID: prevGen,
                  receiptCandidateGeneration: receipt.candidate.generation,
                  source: .sidecar(prevTiming))
                unresolvedReceipts.insert(meetingID)
                deps.log("meeting previous timing sidecar settle failed error=\(type(of: error))")
              }
            } else if case .unreadable = companionLoad, receipt.previousTimingSidecar == nil {
              preservedUnsettledTiming = true
              timingOnlyPendingReceipts[meetingID] = PendingTimingSettlement(
                rowID: record.transcriptID, attemptID: prevGen,
                receiptCandidateGeneration: receipt.candidate.generation,
                source: .reloadCompanion(candidateTimingOmitted: true))
              unresolvedReceipts.insert(meetingID)
              deps.log(
                "meeting previous companion timing unreadable at launch; retaining receipt for retry"
              )
            }
          }
          if !preservedUnsettledTiming {
            await deps.discardPendingTranscriptTiming(
              receipt.candidateRow.id, receipt.candidate.generation)
            do {
              try await writer.run { try $0.clearTranscriptReplacement(meeting: meetingID) }
            } catch {
              deps.log("meeting commit receipt clear failed error=\(type(of: error))")
              unresolvedReceipts.insert(meetingID)
            }
          }
        }
      }
    }
    return committed
  }

  private func publish() {
    meetings = records.values.sorted { $0.createdAt > $1.createdAt }
  }

  #if DEBUG
    func waitForLaunchRecoveryForTesting() async {
      if let launchTask { await launchTask.value }
    }

    func waitForQueueIdleForTesting() async {
      while let task = queueTask { await task.value }
    }

    /// The deadline each Delete All mark was given, in order (#4102), so a test can see one
    /// deadline shared by every meeting rather than read the clock.
    @ObservationIgnored private(set) var deleteAllMarkDeadlinesForTesting: [DispatchTime] = []
    /// Runs after an ordinary write landed and before its answer is applied, so a test can
    /// hold that answer behind later writes in a chosen order (#4102).
    var writeWillAnswerForTesting: (@MainActor (MeetingRecord) async -> Void)? {
      get { persistence.writeWillAnswerForTesting }
      set { persistence.writeWillAnswerForTesting = newValue }
    }
    /// The live copy and an open deletion, so a test can see a change has reached the
    /// coordinator before it releases a held write (#4102).
    func liveRecordForTesting(_ id: UUID) -> MeetingRecord? { live[id] }
    func isDeletingForTesting(_ id: UUID) -> Bool { deleting.contains(id) }
    /// #4013: called when a roster read has passed its first check and is about to wait on the
    /// file queue, so a test can start a deletion exactly then.
    @ObservationIgnored var rosterReadAdmittedForTesting: (@MainActor () -> Void)?
    /// #4350: called when `startSpeakerSession` returns for a recording, on every path (a late
    /// result from a stopped recording included).
    @ObservationIgnored var speakerSessionStartFinishedForTesting: (@MainActor (UUID) -> Void)?
    /// #4893: called when a segment update returns, on every path (a late disk answer included).
    @ObservationIgnored var segmentFinalizedForTesting: (@MainActor (UUID) -> Void)?
    /// #4350: the frozen mute rules (with the recording's Zoom words) and whose they are.
    var speakerMuteRulesForTesting: (meetingID: UUID, rules: CallMuteRules)? { speakerMuteRules }
  #endif

  // MARK: - Start and stop

  /// Starts a meeting. `captureCallSound` is the call-sound choice the Start was admitted with
  /// (`MeetingStartFlow` decides the explainer on it); nil reads the setting now. Either way it
  /// is frozen here, before any wait, so a switch flipped during the start never changes this
  /// recording (#3972 C5b review r1).
  /// The result names what this Start did, and the meeting it created when it created one, so a
  /// caller never infers it from the newest meeting.
  @discardableResult
  func start(
    from entryPoint: MeetingEntryPoint, captureCallSound: Bool? = nil,
    callApp: CallAppFamily? = nil,
    microphone suppliedMicrophone: PermissionQueryOutcome<AVAuthorizationStatus>? = nil
  ) async
    -> StartOutcome
  {
    guard phase == .idle, !quitting else { return .notIdle }
    #if DEBUG
      guard !importingFixture else { return .notIdle }
    #endif
    let captureCall = captureCallSound ?? deps.captureCallSound()
    // #4105: the transcript language this Start asked for, read before any wait so a change
    // during the waits belongs to the next meeting.
    let transcriptLanguage = deps.meetingLanguage()
    let transcriptEngine = deps.meetingTranscriptEngine()
    notice = nil
    let liveVocabulary = deps.liveVocabulary()
    let generation: Int
    if let suppliedMicrophone {
      if Task.isCancelled { return .superseded(meetingID: nil) }
      switch suppliedMicrophone {
      case .value(.authorized):
        break
      case .value:
        notice = .microphoneDenied
        emitStartFailed(entryPoint, microphone: .denied)
        return .refused(.microphoneDenied)
      case .unavailable:
        notice = .microphoneUnavailable
        emitStartFailed(entryPoint, microphone: .failed)
        return .refused(.microphoneUnavailable)
      case .cancelled:
        return .superseded(meetingID: nil)
      }
      startGeneration += 1
      generation = startGeneration
      phase = .starting
      callSoundFailedWhileStarting = false
      workChanged()
    } else if let checkMicrophone = deps.checkMicrophone {
      startGeneration += 1
      generation = startGeneration
      phase = .starting
      callSoundFailedWhileStarting = false
      workChanged()
      let outcome = await checkMicrophone()
      // Check ownership first: only the current `.starting` owner may write or release state.
      guard isCurrentStart(generation) else { return .superseded(meetingID: nil) }
      if Task.isCancelled || outcome == .cancelled || !(deps.isSetUp?() ?? true) {
        phase = .idle
        workChanged()
        return .superseded(meetingID: nil)
      }
      switch outcome {
      case .value(.authorized):
        break
      case .value:
        phase = .idle
        notice = .microphoneDenied
        emitStartFailed(entryPoint, microphone: .denied)
        workChanged()
        return .refused(.microphoneDenied)
      case .unavailable:
        phase = .idle
        notice = .microphoneUnavailable
        emitStartFailed(entryPoint, microphone: .failed)
        workChanged()
        return .refused(.microphoneUnavailable)
      case .cancelled:
        phase = .idle
        workChanged()
        return .superseded(meetingID: nil)
      }
    } else {
      if Task.isCancelled { return .superseded(meetingID: nil) }
      guard deps.microphoneAuthorized() else {
        notice = .microphoneDenied
        emitStartFailed(entryPoint, microphone: .denied)
        return .refused(.microphoneDenied)
      }
      startGeneration += 1
      generation = startGeneration
      phase = .starting
      callSoundFailedWhileStarting = false
      workChanged()
    }
    // #4893: the disk read waits off the main thread, with this Start already `.starting` so no
    // second Start gets in meanwhile.
    let free = await deps.freeDiskBytes()
    // A Stop or quit while waiting already owns the outcome.
    guard isCurrentStart(generation) else { return .superseded(meetingID: nil) }
    if let free, free < Self.diskFloorBytes {
      phase = .idle
      notice = .lowDisk
      emitStartFailed(entryPoint, microphone: .off)
      workChanged()
      return .refused(.lowDisk)
    }
    guard await deps.settleDictationHold() else {
      // A Stop or quit while waiting already owns the outcome.
      guard isCurrentStart(generation) else { return .superseded(meetingID: nil) }
      phase = .idle
      notice = .finishDictationFirst
      emitStartFailed(entryPoint, microphone: .off)
      workChanged()
      return .refused(.finishDictationFirst)
    }
    guard isCurrentStart(generation) else { return .superseded(meetingID: nil) }
    // #4017 R11: one start time for the calendar lookup and the record; the name is set on the
    // record before it is first written, so no published record is ever renamed from here.
    let startedAt = Date()
    let calendar = await deps.meetingCalendarAtStart(startedAt)
    // A Stop or quit during the lookup owns the outcome: nothing was created.
    guard isCurrentStart(generation) else { return .superseded(meetingID: nil) }
    // A detected Start whose detection, app switch or call changed during the waits starts
    // nothing (review r4 F1).
    if entryPoint == .detected {
      let wanted = await deps.detectedStartWanted()
      // A Stop or a newer Start during that read owns the state (review r13 F1).
      guard isCurrentStart(generation) else { return .superseded(meetingID: nil) }
      if !wanted {
        phase = .idle
        workChanged()
        return .superseded(meetingID: nil)
      }
    }
    var record = MeetingRecord(
      title: calendar?.title, createdAt: startedAt, engine: transcriptEngine,
      trackStatus: [.microphone: .captured, .callSound: captureCall ? .captured : .off])
    // #4012: the call app a detected Start was for, so the fallback name says "Zoom call".
    record.callApp = callApp
    // #4105: in the record before its first save, so recovery and retry use this value.
    record.transcriptLanguageMode = transcriptLanguage
    // #3973 C2: the attempt this Start asked for, frozen from the same read.
    record.beginAttempt(record.attemptFromStartValues(supports: deps.engineSupportsLanguage))
    let meetingID = record.id
    do {
      let created = record
      try await writer.run { try $0.create(created) }
    } catch {
      guard isCurrentStart(generation) else { return .superseded(meetingID: nil) }
      phase = .idle
      notice = .recordingStoppedFileError
      emitStartFailed(entryPoint, microphone: .off)
      workChanged()
      return .refused(.recordingStoppedFileError)
    }
    // Stopped while the folder was created, or (a detected Start) detection, its app switch or
    // the call changed meanwhile (review r5 F2): nothing was recorded into it.
    var withdrawn = false
    if entryPoint == .detected { withdrawn = !(await deps.detectedStartWanted()) }
    guard isCurrentStart(generation), !withdrawn else {
      do {
        try await writer.run { try $0.deleteFolder(meeting: meetingID) }
      } catch {
        // An empty folder left behind; launch recovery lists it as an empty meeting.
        deps.log("meeting start cleanup failed error=\(type(of: error))")
      }
      if withdrawn, isCurrentStart(generation) {
        phase = .idle
        workChanged()
      }
      return .superseded(meetingID: nil)
    }
    // Created durably above. The attempt begins: its facts are frozen here, so a later Start
    // never changes them.
    persistence.adopt(record)
    openAttempts[meetingID] = AttemptFacts(entryPoint: entryPoint, diskStopped: false)
    if let attempt = record.pendingAttempt, let lookups = liveVocabulary.lookups {
      wordSnapshots[meetingID] = (attempt.attemptID, lookups)
    }
    publish()
    let mic = deps.microphoneSelection()
    let saves = MeetingSegmentSaves()
    segmentSaves[meetingID] = saves
    let recorder = deps.makeRecorder(
      MeetingRecorder.Configuration(
        meetingID: meetingID, folder: deps.store.folder(for: meetingID),
        captureCallSound: captureCall, microphoneUID: mic.uid, inputChannelByDeviceUID: mic.channels
      ),
      { [weak self] track, info in
        // #4118: taken in here, on the writer's thread; one main-actor update per burst.
        guard saves.append(track: track, info: info) else { return }
        Task { @MainActor in
          await self?.segmentFinalized(meetingID: meetingID, saves: saves)
        }
      },
      { [weak self] track, error in
        Task { await self?.trackFailed(meetingID: meetingID, track: track, error: error) }
      })
    // #3973: live words' inputs are this recording's, read once now. Their pumps and the
    // recorder's observer exist before capture starts, so the first samples are buffered;
    // engines start only once capture did.
    let liveClockStart = ContinuousClock.now
    recorder.liveSamples = deps.liveWords?.prepareCapture(meetingID: meetingID)
    // Reachable while it starts, so a Stop or a quit in the meantime reaches it.
    self.recorder = recorder
    activeMeetingID = meetingID
    let result: MeetingRecorder.StartResult
    do {
      result = try await recorder.start()
    } catch {
      // No engine starts for a recording that never captured (a Stop that took over already
      // retired them).
      deps.liveWords?.captureFailed(meetingID: meetingID)
      // A stop or quit that took over owns the recorder and the record.
      guard isCurrentStart(generation) else { return .superseded(meetingID: meetingID) }
      deps.log("meeting start failed error=\(String(describing: error).prefix(80))")
      discardSegmentSaves(meetingID)
      // The current state ends now; the old meeting's files are dealt with apart from it, so a
      // new Start during the inspection below is never touched by it.
      self.recorder = nil
      activeMeetingID = nil
      phase = .idle
      // #4601 §3.7: permission was settled before the start; this asks the one shared decision.
      notice =
        MicrophoneStartFailure.isNotResponding(error)
        ? .microphoneNotResponding : .microphoneUnavailable
      workChanged()
      // Its row is decided by what reached disk: `start_failed` when nothing did, else the
      // attempt goes on to the terminal of the audio it kept.
      await cleanUpFailedStart(meetingID)
      return .failed(meetingID: meetingID)
    }
    guard isCurrentStart(generation) else {
      // A stop or quit took over while starting; it owns the recorder and the record.
      return .superseded(meetingID: meetingID)
    }
    // A detected Start withdrawn while capture started (review r6 F1): the attempt is stopped
    // and removed, so nothing it captured becomes a meeting.
    var wantedAfterCapture = true
    if entryPoint == .detected { wantedAfterCapture = await deps.detectedStartWanted() }
    // A Stop or a newer Start during that read owns the recorder and the record (r13 F1).
    guard isCurrentStart(generation) else { return .superseded(meetingID: meetingID) }
    if !wantedAfterCapture {
      // Still `.starting` with this meeting active: Stop closes its recorder.
      await stop(reason: .failed)
      await delete(meetingID: meetingID)
      return .superseded(meetingID: nil)
    }
    record = live[meetingID] ?? record
    // #4124: a call-sound failure the recorder reported during the waits above wins over the
    // startup answer, even when saving that failure failed and rolled the live record back.
    let callSound: MeetingTrackStatus =
      callSoundFailedWhileStarting ? .failed : result.callSound
    record.trackStatus[.callSound] = callSound
    // #4355 PR B: the echo cleaner this recording ran with, frozen at Start and saved with the
    // record, so the final pass never reconstructs it. A call sound that failed meanwhile has
    // none (its cleaned copy was stopped).
    record.echoProvenance = callSound == .captured ? result.echoProvenance : nil
    callSoundStatus = callSound
    if callSound == .failed { notice = .callSoundFailed }
    if callSound == .unsupported { notice = .callSoundUnavailable }
    boundMicrophoneUID = recorder.boundMicrophoneUID
    deps.log("meeting recording started bound=\(boundMicrophoneUID ?? "unknown")")
    if let token = deps.beginActivity() { activity = token }
    phase = .recording(meetingID: meetingID, startedAt: record.createdAt)
    startMuteFollow(meetingID: meetingID, recorder: recorder)
    // #4286: the matched event's facts are saved only now that the Start has committed, and not
    // awaited, so Start gains no wait. Best effort: a Stop does not cancel it (the meeting is
    // kept), a deletion is refused by the documents owner and the store, and a failure only
    // logs.
    if let calendar {
      let facts = MeetingCalendarFacts.facts(from: calendar, at: startedAt)
      Task { [documents] in await documents.recordFacts(meetingID, facts) }
    }
    // #4013 13B: every recording, however it started, gets one speaker session. Not awaited:
    // Start goes on at once, and the session checks after its own wait that this recording is
    // still the one recording.
    Task { [weak self] in
      await self?.startSpeakerSession(meetingID: meetingID, recorder: recorder)
    }
    var captured: Set<MeetingTrackKind> = [.microphone]
    if callSound == .captured { captured.insert(.callSound) }
    deps.liveWords?.captureStarted(
      meetingID: meetingID, captured: captured, vocabulary: liveVocabulary,
      clock: { Int((ContinuousClock.now - liveClockStart) / .milliseconds(1)) })
    await persist(record)
    return .recording(meetingID: meetingID)
  }

  /// #4012: whether a Start now would be refused for a reason known before it begins (the
  /// microphone refused, too little disk). A switch to a new call checks this before it stops
  /// the meeting recording now. Asks and changes nothing.
  /// #4232: where one transcription attempt's notes stand, for the call panel's notes card.
  enum NotesFact: Equatable {
    /// Still to be written, or written but not yet in History (Open could not show it yet).
    case writing
    /// The attempt's transcript is committed and its History row is published.
    case ready
    /// Nothing more to say: the meeting is gone or being deleted, failed, notes-only,
    /// interrupted, or another attempt replaced this one (Transcribe again).
    case ended
  }

  /// #4232: the attempt a recording will transcribe; nil when the meeting has none pending.
  func pendingAttemptID(meetingID: UUID) -> UUID? {
    live[meetingID]?.pendingAttempt?.attemptID
  }

  /// #4232: the notes card's one read. Ready uses the same published-row test as the launch
  /// summary resume (`live[...].state == .ready`, not deleting, no unpublished receipt).
  func notesFollowUp(meetingID: UUID, followedAttemptID: UUID) -> NotesFact {
    Self.notesFact(
      record: live[meetingID], followedAttemptID: followedAttemptID,
      published: unpublishedReceipts[meetingID] == nil)
  }

  /// The decision behind `notesFollowUp`, on one record. `published`: no History publication
  /// is still owed for this meeting.
  nonisolated static func notesFact(
    record: MeetingRecord?, followedAttemptID: UUID, published: Bool
  ) -> NotesFact {
    guard let record, !record.deletionRequested else { return .ended }
    // Another attempt pending (Transcribe again) or committed means this one was replaced.
    if let pending = record.pendingAttempt?.attemptID, pending != followedAttemptID {
      return .ended
    }
    switch record.state {
    case .failed, .notesOnly, .interrupted: return .ended
    case .ready:
      guard record.committedTranscriptAttemptID == followedAttemptID else { return .ended }
      return published ? .ready : .writing
    case .recording, .stopping, .queued, .processing: return .writing
    }
  }

  /// #4232: whether the Mac's sound is being captured for `meetingID`, the recording now.
  func callSoundCaptured(meetingID: UUID) -> Bool {
    guard case .recording(meetingID, _) = phase else { return false }
    return callSoundStatus == .captured
  }

  /// #4893: refreshes the disk-space value `startWouldBeRefused` reads, off the main thread.
  func refreshStartCapacity() async { _ = await deps.freeDiskBytes() }

  func startWouldBeRefused(includingMicrophone: Bool = true) -> Bool {
    if includingMicrophone && !deps.microphoneAuthorized() { return true }
    if let free = deps.cachedFreeDiskBytes(), free < Self.diskFloorBytes { return true }
    return false
  }

  /// What one `start` did.
  enum StartOutcome: Equatable {
    /// Recording `meetingID`, which this Start created.
    case recording(meetingID: UUID)
    /// Refused before recording; the notice says why.
    case refused(Notice)
    /// A Stop or quit took over while it started; `meetingID` when a meeting was created.
    case superseded(meetingID: UUID?)
    /// The recorder did not start; whatever reached disk for `meetingID` is kept.
    case failed(meetingID: UUID)
    /// A meeting was already starting, recording or stopping, or the app is quitting.
    case notIdle
  }

  private func isCurrentStart(_ generation: Int) -> Bool {
    startGeneration == generation && phase == .starting && !quitting
  }

  /// The recorder closed what it opened before throwing, and the microphone can be lost after
  /// it delivered: keep anything on disk; delete only an attempt that wrote nothing.
  private func cleanUpFailedStart(_ meetingID: UUID) async {
    let folder = deps.store.folder(for: meetingID)
    let recover = deps.recoverFolder
    let inventory = live[meetingID]?.compressedAudio
    fileWorkInFlight += 1
    // Detached, not `Task {}`: this type is @MainActor and a plain Task inherits it; recovery
    // reads and syncs files. Awaited at once.
    let report = await Task.detached(priority: .userInitiated) { recover(folder, inventory) }
      .value
    fileWorkInFlight -= 1
    // A quit meanwhile leaves the folder to launch recovery.
    guard !quitting, var record = live[meetingID] else { return }
    let wroteNothing =
      report.problems.isEmpty && report.segments.values.allSatisfy { $0.isEmpty }
    if wroteNothing {
      // Notes typed while it started are saved first; the state then follows what is durable
      // (R53, R56; Codex C7 r1). The meeting is read again after every await, and the folder is
      // removed only once the notes owner fenced it empty in the same step (Codex C7 r2), so a
      // note typed during the removal is never dropped.
      while true {
        let notes = await documents.ensureNotesDurable(meetingID)
        // The durable mark decides, like `isStillOwned` (#4102).
        guard !quitting, !deleting.contains(meetingID), var current = live[meetingID],
          records[meetingID]?.deletionRequested != true
        else { return }
        current.trackStatus[.microphone] = .failed
        switch notes {
        case .saved:
          current.endedAt = Date()
          current.failureCode = "microphone_unavailable"
          current.markNotesOnly()
          if await persist(current) { endAttempt(current, outcome: .startFailed) }
          return
        case .failed, .unknown:
          // Notes may exist and are not proven saved: the folder is kept.
          if notes == .failed { notice = .storageFailed }
          current.endedAt = Date()
          current.state = .failed
          current.failureCode = "microphone_unavailable"
          if await persist(current) { endAttempt(current, outcome: .startFailed) }
          return
        case .none:
          // Notes arrived since the check: decide again on what is saved now.
          guard let fence = documents.fenceEmptyForRemoval(meetingID) else { continue }
          endAttempt(current, outcome: .startFailed)
          do {
            try await writer.run { try $0.deleteFolder(meeting: meetingID) }
            persistence.remove(meetingID)
            publish()
          } catch {
            deps.log("meeting start cleanup failed error=\(type(of: error))")
            // A quit or a deletion meanwhile owns the meeting now.
            guard !quitting, !deleting.contains(meetingID), var failed = live[meetingID],
              records[meetingID]?.deletionRequested != true
            else { return }
            documents.reopen(meetingID, token: fence)
            failed.state = .failed
            failed.failureCode = "microphone_unavailable"
            await persist(failed)
          }
          return
        }
      }
    }
    // What was captured is processed like any interrupted meeting.
    record.trackStatus[.microphone] = .failed
    record.state = .queued
    record.wasInterrupted = true
    record.endedAt = Date()
    record.failureCode = "microphone_lost"
    await persist(record)
    startQueueIfNeeded(resetRefusals: true)
  }

  /// #4249: call detection's facts about this recording (link, last countdown trigger, Keep
  /// count), kept on its open attempt for `meeting.ended`. A meeting that is not this attempt's
  /// is ignored.
  func noteCallFacts(
    meetingID: UUID, link: MeetingEndedTelemetry.CallLink?,
    endTrigger: MeetingEndedTelemetry.EndTrigger?, keepCount: Int
  ) {
    guard openAttempts[meetingID] != nil else { return }
    var provenance = openAttempts[meetingID]?.provenance ?? .init()
    provenance.callLink = link ?? provenance.callLink
    provenance.endTrigger = endTrigger ?? provenance.endTrigger
    provenance.keepCount = keepCount
    openAttempts[meetingID]?.provenance = provenance
  }

  /// #4249: the first accepted stop's reason is frozen on the attempt; a later stop or a late
  /// completion cannot replace it.
  private func freezeStopReason(_ reason: MeetingEndedTelemetry.StopReason, for meetingID: UUID) {
    guard openAttempts[meetingID] != nil, openAttempts[meetingID]?.provenance?.stopReason == nil
    else { return }
    var provenance = openAttempts[meetingID]?.provenance ?? .init()
    provenance.stopReason = reason
    openAttempts[meetingID]?.provenance = provenance
  }

  /// Stops the recording (also while it is still starting) and queues its pass. `reason` says
  /// which route stopped it (#4249); every caller names one.
  func stop(reason: MeetingEndedTelemetry.StopReason) async {
    let meetingID: UUID
    switch phase {
    case .recording(let id, _): meetingID = id
    case .starting:
      guard let id = activeMeetingID else {
        // Still waiting for the dictation hold or the folder: nothing records yet.
        startGeneration += 1
        phase = .idle
        workChanged()
        return
      }
      meetingID = id
    case .idle, .stopping: return
    }
    freezeStopReason(reason, for: meetingID)
    startGeneration += 1
    phase = .stopping(meetingID: meetingID)
    // #4013 chunk 13A: speaker capture closes now; its final save lands before the pass reads it.
    let session = takeSpeakerSession(meetingID)
    session?.closeAdmission()
    if let session { unsavedSpeakerSessions[meetingID] = session }
    // #4248: the follower's final stretch is queued on the microphone writer before its close,
    // so the held tail is released against it.
    endMuteFollow(meetingID)
    // Stays reachable until the files are closed, so a quit meanwhile takes it over.
    let recorder = self.recorder
    // #4248: the recorder stops first. Its microphone writer releases the held tail (the last
    // 3 s, with muted stretches silenced) to live words while it closes the files; only then do
    // live words seal their pumps and drain them. Stop never waits for recognition.
    let report = await recorder?.stop()
    // Tests' fake recorders have no writer; the receipt reads the production recorder only.
    traceMuteWriter((recorder as? MeetingRecorder)?.microphoneHealth)
    adoptMuteSummary(for: meetingID, health: recorder?.microphoneHealth)
    // #3973, #4097: then live words retire without waiting; their cleanup drains held audio and
    // kept events and closes admission. The lines stay until the transcript is ready. A quit
    // during the close already retired them (`quit()`), so this changes nothing then.
    deps.liveWords?.stop()
    // #4355 PR C: the live speaker summary is frozen by that stop, before any later meeting.
    if let summary = deps.liveWords?.speakers?.frozenSummary(for: meetingID) {
      openAttempts[meetingID]?.liveSpeakers = summary
    }
    // A quit during the close owns the outcome (interrupted, its own deadline).
    guard !quitting else { return }
    // A final log that could not be saved stays owned here, for a quit to save.
    if let session, await session.finish(), unsavedSpeakerSessions[meetingID] === session {
      unsavedSpeakerSessions[meetingID] = nil
    }
    guard !quitting else { return }
    adoptCallSoundSummary(report, for: meetingID)
    self.recorder = nil
    endActivity()
    if var record = live[meetingID] {
      finishSegmentSaves(meetingID, into: &record)
      apply(report, to: &record)
      record.endedAt = Date()
      if report.map(Self.anyCloseTimedOut) ?? false {
        // The writer's queued close still owns that file: never read it now. The next launch
        // recovers it once nothing owns it (R15).
        record.state = .interrupted
        record.wasInterrupted = true
        closeOwned.insert(meetingID)
      } else {
        record.state = .queued
      }
      if await persist(record) == false, !quitting, live[meetingID] != nil {
        // #4267: retry the same stopped record once before leaving recovery to the next launch.
        preserveEditsDuringStop(into: &record)
        if await persist(record) == false, !quitting, live[meetingID] != nil {
          record.state = .interrupted
          record.wasInterrupted = true
          closeOwned.insert(meetingID)
          preserveEditsDuringStop(into: &record)
          persistence.adoptLive(record)
        }
      }
    }
    activeMeetingID = nil
    boundMicrophoneUID = nil
    phase = .idle
    workChanged()
    startQueueIfNeeded(resetRefusals: true)
    await documents.flush(meetingID)
  }

  // #4267: keep concurrent edits without replacing Stop's final state or capture report.
  private func preserveEditsDuringStop(into record: inout MeetingRecord) {
    guard let current = live[record.id] else { return }
    record.title = current.title
    record.deletionRequested = current.deletionRequested
  }

  /// #4121: keeps the recorder's frozen call-sound summary on the open attempt, for its
  /// `meeting.ended` row. A report without one changes nothing.
  private func adoptCallSoundSummary(_ report: MeetingRecorder.StopReport?, for meetingID: UUID) {
    // #4355 PR B: frozen by the recorder when its echo worker settled, first stop wins.
    if let echo = report?.echoSummary, openAttempts[meetingID]?.echo == nil {
      openAttempts[meetingID]?.echo = echo
    }
    guard let summary = report?.callSoundSummary else { return }
    openAttempts[meetingID]?.callSound = summary
  }

  /// #4248: freezes the stopped recording's mute following on its open attempt, read after the
  /// writer closed (a quit whose close timed out reads what had run). Converts queue host ticks
  /// with the live timebase and silenced frames at the meeting rate.
  private func adoptMuteSummary(for meetingID: UUID, health: MeetingTrackWriter.Health?) {
    guard let stopping = stoppingMuteFollows.removeValue(forKey: meetingID) else { return }
    let totals = stopping.gate.totals
    let base = CallSpeakerTimeline.liveTimebase
    func seconds(_ ticks: UInt64) -> Double {
      Double(ticks) * Double(base.numer) / Double(base.denom) / 1_000_000_000
    }
    openAttempts[meetingID]?.muteFollow = MuteFollowSummary(
      enabledAtStop: stopping.enabledAtStop, eligibleSeconds: seconds(totals.eligibleTicks),
      unknownSeconds: seconds(totals.unknownTicks),
      silencedSeconds: Double(health?.silencedFrames ?? 0) / MeetingAudioFormat.sampleRate,
      reads: totals.readings)
  }

  private static func anyCloseTimedOut(_ report: MeetingRecorder.StopReport) -> Bool {
    report.microphone == .timedOut || report.callSound == .timedOut
  }

  /// A track whose file did not close cleanly is marked failed, never reported finished; its
  /// files stay for recovery.
  private func apply(_ report: MeetingRecorder.StopReport?, to record: inout MeetingRecord) {
    guard let report else { return }
    for (track, outcome) in [
      (MeetingTrackKind.microphone, report.microphone), (.callSound, report.callSound),
    ] {
      guard let outcome else { continue }
      switch outcome {
      case .finalized: continue
      case .failed, .timedOut:
        record.trackStatus[track] = .failed
        deps.log("meeting track close outcome=\(outcome) track=\(track.rawValue)")
      }
    }
  }

  private func segmentFinalized(meetingID: UUID, saves: MeetingSegmentSaves) async {
    #if DEBUG
      defer { segmentFinalizedForTesting?(meetingID) }
    #endif
    guard !quitting, meetingID == activeMeetingID, segmentSaves[meetingID] === saves,
      let record = live[meetingID]
    else { return }
    let update = saves.update()
    for track in MeetingTrackKind.allCases {
      if let count = update.notes[track] {
        deps.log(
          "meeting segment rate high track=\(track.rawValue) segmentsAtLeast=\(count) "
            + "windowMs=\(MeetingSegmentSaves.rateWindowMs)")
      }
    }
    // The checkpoint itself comes from `persist`'s projection.
    if update.shouldSave { await persist(record) }
    // #4893: after the off-main read, act only for the meeting that still owns this segment.
    if let free = await deps.freeDiskBytes(), free < Self.diskFloorBytes, !quitting, isRecording,
      meetingID == activeMeetingID, segmentSaves[meetingID] === saves,
      !deleting.contains(meetingID), live[meetingID]?.deletionRequested != true
    {
      notice = .stoppedLowDisk
      openAttempts[meetingID]?.diskStopped = true
      await stop(reason: .disk)
    }
  }

  private func trackFailed(meetingID: UUID, track: MeetingTrackKind, error: Error) async {
    deps.log("meeting track failed track=\(track.rawValue) error=\(type(of: error))")
    guard !quitting, meetingID == activeMeetingID, var record = live[meetingID] else { return }
    record.trackStatus[track] = .failed
    if track == .callSound, phase == .starting { callSoundFailedWhileStarting = true }
    if track == .microphone {
      notice = .recordingStoppedFileError
    } else {
      callSoundStatus = .failed
      notice = .callSoundFailed
    }
    await persist(record)
    if track == .microphone, meetingID == activeMeetingID { await stop(reason: .failed) }
  }

  private func endActivity() {
    if let activity { deps.endActivity(activity) }
    activity = nil
  }

  // MARK: - Queue

  /// `resetRefusals`: a start the user or the app's lifecycle asked for, which tries meetings
  /// whose pass could not save its start again (#5232).
  private func startQueueIfNeeded(resetRefusals: Bool = false) {
    if resetRefusals { automaticRetryRefused.removeAll() }
    guard queueTask == nil, !quitting else { return }
    #if DEBUG
      guard !importingFixture else { return }
    #endif
    queueTask = Task { [weak self] in
      await self?.drainQueue()
      self?.queueTask = nil
    }
  }

  private func drainQueue() async {
    // Each meeting at most once per drain, so a meeting whose state could not be saved never
    // makes the queue run it again.
    var attempted: Set<UUID> = []
    retriedDuringDrain = []
    defer { retriedDuringDrain = [] }
    queueWaitsForSpace = false
    while !quitting {
      // A meeting the user asked to transcribe again during this drain gets one more turn; a
      // failed pass never adds one (#4008).
      attempted.subtract(retriedDuringDrain)
      retriedDuringDrain = []
      guard
        let next = meetings.last(where: {
          isQueueEligible($0) && !attempted.contains($0.id)
            && !automaticRetryRefused.contains($0.id)
        })
      else { break }
      let free = await deps.freeDiskBytes()
      guard !quitting else { return }
      // #4893: a meeting deleted, emptied or closed during the read is skipped, notice untouched.
      guard isQueueEligible(next.id) else { continue }
      if let free, free < Self.diskFloorBytes {
        // Stays queued; Transcribe again (offered while the queue waits for space), a later
        // launch or a new Stop tries again, each through this same disk check.
        notice = .lowDisk
        queueWaitsForSpace = true
        return
      }
      // Counted only once its pass starts (#5232): a meeting passed over while it was blocked
      // is selected again when it is free and the drain is still running.
      attempted.insert(next.id)
      await process(next.id)
    }
  }

  /// #5232: the one place a meeting that just became queue-eligible starts the queue. Fed by
  /// every end of a blocker the queue cannot see end itself: a Delete or Delete audio claim
  /// released, and a record write answered (`recordSettled`). A running drain selects again
  /// after each pass, a low-disk wait keeps waiting for an explicit start, and a meeting whose
  /// pass could not save its start is not retried from here.
  private func queueMayHaveWork(_ id: UUID) {
    if launchTask != nil {
      wakesAfterLaunch.insert(id)
      return
    }
    guard !quitting, queueTask == nil, !queueWaitsForSpace, isQueueEligible(id),
      !automaticRetryRefused.contains(id)
    else { return }
    startQueueIfNeeded()
  }

  /// #5232: a write answer that made the record queue-eligible, success or failure (a failed
  /// Delete mark rolling back, a rename that saved a queued state), looks at that meeting. An
  /// answer that changed nothing the queue reads never does.
  private func recordSettled(_ id: UUID, before: MeetingRecordPersistence.Copies) {
    guard !Self.recordAllowsQueue(shown: before.shown, live: before.live),
      Self.recordAllowsQueue(shown: records[id], live: live[id])
    else { return }
    queueMayHaveWork(id)
  }

  /// The record half of queue eligibility, from both copies.
  private static func recordAllowsQueue(shown: MeetingRecord?, live: MeetingRecord?) -> Bool {
    guard let shown, let live else { return false }
    // The live copy decides (#3994): a Delete audio whose save is still on its way has
    // already changed it, while `meetings` still shows the meeting queued. Delete All marks
    // the live copy first (#5232).
    return shown.state == .queued && !shown.deletionRequested
      && live.state == .queued && live.audioKept && !live.deletionRequested
  }

  /// Whether the queue may run `id` now, from the current shown and live records.
  private func isQueueEligible(_ id: UUID) -> Bool {
    meetings.first(where: { $0.id == id }).map(isQueueEligible) ?? false
  }

  private func isQueueEligible(_ shown: MeetingRecord) -> Bool {
    let id = shown.id
    return Self.recordAllowsQueue(shown: shown, live: live[id])
      // Selection equals admission (#5232): a pass, Stop, Delete or Delete audio owning the
      // meeting (`isActive`) is never selected only to be refused by `process`.
      && !isActive(id) && !closeOwned.contains(id)
      // #3973 C2: a receipt this launch could not settle is never written over; the
      // meeting waits for the next launch. A timing-only pending receipt never blocks queue retry (#5044).
      && !hasUnresolvedTranscriptReceipt(id)
  }

  private func process(_ meetingID: UUID) async {
    // The claim is synchronous and comes before the first await (#3994): from here no Delete
    // audio, Retry or second pass can start on this meeting (`isActive`), and a meeting whose
    // audio removal began is never claimed.
    guard var record = live[meetingID], record.state == .queued, record.audioKept,
      !isActive(meetingID), isStillOwned(meetingID)
    else { return }
    processing = Processing(meetingID: meetingID, stage: nil)
    withdrawAudioCompaction(meetingID)
    workChanged()
    // #3973 C2: a meeting queued before attempts existed runs its saved Start values as an
    // attempt, saved with this write; Settings are never read here.
    if record.pendingAttempt == nil { record.beginAttempt(record.attemptFromStartValues()) }
    let attempt = record.pendingAttempt ?? record.attemptFromStartValues()
    let snapshot = wordSnapshots[meetingID]
    let wordLookups = snapshot?.attemptID == attempt.attemptID ? snapshot?.lookups : nil
    record.state = .processing
    let admitted = await persist(record)
    guard admitted, isStillOwned(meetingID) else {
      // The pass never began: the claim is released without the pass's own ending (its live
      // words stay, nothing was decoded). A deletion waiting on the claim goes on.
      if !admitted { automaticRetryRefused.insert(meetingID) }
      releaseProcessingClaim()
      return
    }
    // #5232: a pass reaching an ending sends its `meeting.ended` row even when no Stop, Retry
    // or launch recovery opened the attempt (a meeting recovery skipped behind a pending
    // Delete mark that then rolled back). The recording's facts carry over when known.
    openAttempts[meetingID] =
      openAttempts[meetingID] ?? lastAttemptFacts[meetingID]?.reopened ?? AttemptFacts()
    defer {
      processing = nil
      job = nil
      let waiters = processEndWaiters
      processEndWaiters.removeAll()
      for waiter in waiters { waiter.resume() }
      workChanged()
    }

    // Audio from the files themselves (C2a): partials promoted, frame counts real.
    let folder = deps.store.folder(for: meetingID)
    let recover = deps.recoverFolder
    // #3147 PR4B: the committed compacted inventory, when there is one, is the audio authority.
    let inventory = (live[meetingID] ?? records[meetingID])?.compressedAudio
    fileWorkInFlight += 1
    // Detached, not `Task {}`: this type is @MainActor and a plain Task inherits it, and these
    // are synchronous file reads and fsyncs (minutes of audio). Awaited at once, so nothing
    // outlives the pass or loses its cancellation (the pass checks ownership after each).
    let report = await Task.detached(priority: .utility) { recover(folder, inventory) }.value
    for problem in report.problems { deps.log("meeting recovery problem \(problem)") }
    for problem in report.cleanedProblems { deps.log("meeting cleaned copy problem \(problem)") }
    for finding in report.compressedProblems {
      deps.log("meeting compacted audio finding=\(Self.logCode(finding))")
    }
    var tracks: [MeetingTrackKind: MeetingTrackAudio] = [:]
    var damaged: Set<String> = Set(
      report.problems.compactMap(MeetingDamagedAudio.damagedFileName))
    for kind in MeetingTrackKind.allCases {
      let listed = report.segments[kind] ?? []
      guard !listed.isEmpty else { continue }
      // Detached for the same reason: a synchronous header and frame-count read of every file.
      // A compacted file is read at the recorder's frame count (#3147 PR4B).
      let audio = await Task.detached(priority: .utility) {
        MeetingTrackAudio(segments: listed, in: folder)
      }.value
      for problem in audio.problems { deps.log("meeting track problem \(problem)") }
      damaged.formUnion(audio.problems.compactMap(MeetingDamagedAudio.damagedFileName))
      if !audio.isEmpty { tracks[kind] = audio }
    }
    // #4355 PR B: the microphone copy this attempt reads, decided once here and handed to both
    // transcription and speaker analysis. The echo-cleaned copy only as a complete, matching set
    // with its recording-time provenance; otherwise the raw copy, whole. Damage marking above
    // used raw files only, so a damaged cleaned copy never becomes a gap.
    let recordedProvenance = (live[meetingID] ?? records[meetingID])?.echoProvenance
    var microphoneCopy = MeetingMicrophoneCopy.raw(recordedProvenance)
    if let rawMic = tracks[.microphone],
      let record = live[meetingID] ?? records[meetingID]
    {
      switch MeetingMicrophoneSelection.decide(
        raw: report.segments[.microphone] ?? [], report: report,
        provenance: record.echoProvenance)
      {
      case .cleaned(let cleaned, let provenance):
        let audio = await Task.detached(priority: .utility) {
          MeetingTrackAudio(segments: cleaned, in: folder)
        }.value
        if MeetingMicrophoneSelection.readMatches(audio, raw: rawMic) {
          tracks[.microphone] = audio
          microphoneCopy = .cleaned(provenance)
        } else {
          deps.log("meeting microphone source raw reason=cleaned_read_mismatch")
        }
      case .raw(let reason):
        if reason != .noProvenance {
          deps.log("meeting microphone source raw reason=\(reason.rawValue)")
        }
      }
    }
    var onDisk: [MeetingStore.SegmentFile] = []
    do {
      // #3147 PR4B: damage bounds come from recorder CAF only; an abandoned or uncommitted
      // compacted file must never shorten a damaged segment's gap.
      onDisk = try await writer.run { try $0.segmentFiles(meeting: meetingID) }
        .filter { $0.encoding == .pcmCAF }
    } catch {
      // Recovery already listed this folder; a second listing failing is reported, and the
      // damaged files then have no known bounds to mark.
      deps.log("meeting folder relisting failed error=\(type(of: error))")
    }
    fileWorkInFlight -= 1
    // Damaged files stay on disk; their stretch of the timeline becomes a visible gap (R3).
    // #3147 PR4B: a read of the committed compacted files is bounded by that inventory, so a
    // missing committed file still claims only its own stretch.
    let missingAudio: [MeetingTrackKind: [MeetingTranscriptionJob.MissingAudio]]
    if report.representation == .aacM4A, let inventory {
      missingAudio = MeetingDamagedAudio.missingAudio(
        damaged: damaged, bounds: MeetingDamagedAudio.bounds(of: inventory), readable: tracks)
    } else {
      missingAudio = MeetingDamagedAudio.missingAudio(
        damaged: damaged, onDisk: onDisk, readable: tracks)
    }
    let started = Date()
    guard isStillOwned(meetingID), var current = live[meetingID] else { return }
    // #3147 PR4B: with a committed inventory the record keeps the recorder's descriptors (the
    // inventory's sources, which the selector matches); only a recorder-file read rebuilds them.
    let rebuildSegments = inventory == nil
    if rebuildSegments {
      for kind in MeetingTrackKind.allCases { current.segments[kind] = report.segments[kind] }
    }
    guard !tracks.isEmpty else {
      // #3147 PR4B: a committed compacted copy that cannot be read, with no verified originals,
      // is lost audio (it may come back), never confirmed absence.
      let noAudio =
        report.problems.isEmpty && damaged.isEmpty
        && !report.compressedProblems.contains(.originalsUnavailable)
      // Only confirmed absence with SAVED notes is notes-only (R56; Codex C7 r1): unreadable
      // audio may come back, so it stays failed and keeps Retry.
      let notes: MeetingDocumentsOwner.Durability =
        noAudio ? await documents.ensureNotesDurable(meetingID) : .none
      // Read again after the await: a rename or a deletion mark meanwhile stays.
      guard isStillOwned(meetingID), var failed = live[meetingID] else { return }
      if rebuildSegments {
        for kind in MeetingTrackKind.allCases { failed.segments[kind] = report.segments[kind] }
      }
      failed.failureCode = noAudio ? "no_audio" : "audio_unreadable"
      if notes == .saved {
        failed.markNotesOnly()
      } else {
        if notes == .failed { notice = .storageFailed }
        failed.state = .failed
      }
      if await persist(failed) {
        endAttempt(
          failed, outcome: .failed, gapCount: MeetingDamagedAudio.markerCount(missingAudio))
      }
      return
    }
    // The inventory rebuilt from the files, durable before the pass reads it.
    guard await persist(current), isStillOwned(meetingID) else { return }
    // #4013 chunk 12A: the saved speaker evidence, read once through the file queue; the pass
    // names from this snapshot even if the file changes while it runs.
    let callSpeakers = await callSpeakerEvidenceForPass(meetingID)
    guard isStillOwned(meetingID) else { return }

    let resolved = await deps.resolveEngine(attempt)
    // Read again after the await: a deletion mark or a quit meanwhile wins.
    guard isStillOwned(meetingID) else { return }
    guard let resolution = resolved else {
      // #4578: no speech engine is downloaded. The audio stays; the meeting fails with the
      // reason, and Transcribe again works once an engine is downloaded.
      deps.log("meeting engine unavailable requested=\(attempt.requestedEngine.rawValue)")
      guard var failed = live[meetingID] else { return }
      failed.state = .failed
      failed.failureCode = "no_engine_downloaded"
      if await persist(failed) {
        endAttempt(
          failed, outcome: .failed, gapCount: MeetingDamagedAudio.markerCount(missingAudio))
      }
      return
    }
    if let reason = resolution.fallbackReason {
      deps.log(
        "meeting engine fallback requested=\(attempt.requestedEngine.rawValue) resolved=\(resolution.engine.rawValue) reason=\(reason.rawValue)"
      )
    }
    openAttempts[meetingID]?.resolvedEngine = resolution.engine
    // #5414: the commit receipt and the new History row name the resolved engine before the
    // ready barrier does. The record says so first, so an app too old to know that engine never
    // resumes this meeting around files it cannot read.
    if var noted = live[meetingID] {
      noted.noteResolution(
        requested: attempt.requestedEngine, resolved: resolution.engine,
        reason: resolution.fallbackReason)
      if noted.formatVersion != live[meetingID]?.formatVersion {
        guard await persist(noted), isStillOwned(meetingID) else { return }
      }
    }
    processingResolution = resolution
    let job = deps.makeJob(resolution)
    self.job = job
    job.onWaitingForDictation = { [weak self] waiting in
      guard self?.processing?.meetingID == meetingID else { return }
      self?.processing?.waitingForDictation = waiting
    }
    let checkpoints = MeetingProcessingCheckpointStore(meetingFolder: folder)
    let access = MeetingTranscriptionJob.CheckpointAccess(
      meetingID: meetingID,
      load: {
        if case .checkpoint(let checkpoint) = checkpoints.load() { return checkpoint }
        return nil
      },
      save: { [checkpointWrites, saveCheckpoint = deps.saveCheckpoint] checkpoint in
        checkpointWrites.withLock { $0 += 1 }
        defer { checkpointWrites.withLock { $0 -= 1 } }
        try saveCheckpoint(checkpoints, checkpoint)
      })
    let result: MeetingTranscriptionJob.Result
    do {
      // #4105, #3973 C2: the saved attempt's language and engine, from the record only.
      result = try await job.run(
        tracks: tracks, microphoneCopy: microphoneCopy,
        language: resolution.effectiveLanguage, checkpoint: access,
        missingAudio: missingAudio, callSpeakers: callSpeakers,
        onStage: { [weak self] stage in self?.processing?.stage = stage },
        attempt: attempt)
    } catch MeetingTranscriptionJob.JobError.cancelled {
      return
    } catch {
      guard isStillOwned(meetingID), var failed = live[meetingID] else { return }
      failed.state = .failed
      failed.failureCode =
        (error as? MeetingTranscriptionJob.JobError).map { _ in "engine_unavailable" }
        ?? "pass_failed"
      if await persist(failed) {
        endAttempt(
          failed, outcome: .failed, gapCount: MeetingDamagedAudio.markerCount(missingAudio),
          processingSeconds: Date().timeIntervalSince(started))
      }
      return
    }
    guard isStillOwned(meetingID), let finished = live[meetingID] else { return }

    // #3973 C2 (plan §3 item 5) commit, in order: the receipt (the new History row and the
    // previous generation's facts), the ready barrier, then the History row, then the receipt
    // and the checkpoint are cleared. Before the barrier nothing changed for the user: the
    // previous transcript stays shown and paired with its own facts. After it, the committed
    // transcript is published, now or by the next launch, never rolled back.
    committing = true
    defer { committing = false }
    if let naming = result.naming?.result {
      // Counts only: never a name or a speaker.
      deps.log(
        "meeting speaker names proposed=\(naming.proposals.count) pairs=\(naming.pairProposals)")
    }
    let previousGeneration = finished.committedTranscriptGeneration
    if result.stoppedEarlyPieces > 0 {
      // Counts only.
      deps.log(
        "meeting pieces stopped early count=\(result.stoppedEarlyPieces) replacing=\(previousGeneration != nil)"
      )
    }
    if previousGeneration != nil, result.stoppedEarlyPieces > 0 {
      // #5414 §3.4: a transcript replaces an earlier one only when it is whole. Nothing of this
      // attempt is committed, so the earlier transcript, its times and its model stay, as after
      // any failed Transcribe again. The checkpoint stays too, so a resumed attempt ends the
      // same way.
      var kept = finished
      kept.state = .failed
      kept.failureCode = "pass_failed"
      if await persist(kept) {
        endAttempt(
          kept, outcome: .failed, result: result,
          gapCount: result.failedPieces + MeetingDamagedAudio.markerCount(missingAudio),
          processingSeconds: Date().timeIntervalSince(started))
      }
      return
    }
    let previousRow =
      previousGeneration == nil
      ? nil : try? await deps.durableHistoryRow(finished.transcriptID)
    guard isStillOwned(meetingID) else { return }
    let timelineEndMs: Int? = finished.recordedDurationMs > 0 ? finished.recordedDurationMs : nil
    let pendingForPrev: PendingTimingSettlement? =
      if let prevGen = previousGeneration,
        let pending = timingOnlyPendingReceipts[meetingID],
        pending.attemptID == prevGen
      { pending } else { nil }
    let previousPendingTiming: TranscriptTimingSidecar? =
      if let prevGen = previousGeneration,
        case .sidecar(let rawPrev)? = pendingForPrev?.source
      {
        rawPrev?
          .withAttemptID(prevGen)
          .clamped(toMediaEndMs: rawPrev?.mediaEndMs ?? timelineEndMs)
      } else {
        nil
      }
    let hasUnreadablePreviousPendingTiming: Bool =
      if case .reloadCompanion? = pendingForPrev?.source { true } else { false }
    let candidateTiming = result.composition.timingSidecar?
      .withAttemptID(result.resolved.attemptID)
      .clamped(toMediaEndMs: timelineEndMs)
    let receipt = MeetingTranscriptReplacement(
      meetingID: meetingID,
      previous: previousGeneration.map {
        .init(
          generation: $0, echoTurnIDs: finished.echoTurnIDs,
          speakerOutcomes: finished.speakerOutcomes)
      },
      previousRow: previousRow,
      candidate: .init(
        generation: result.resolved.attemptID, echoTurnIDs: result.composition.echoTurnIDs,
        speakerOutcomes: result.speakerOutcomes),
      candidateRow: Self.transcript(for: finished, result: result),
      candidateTimingSidecar: nil,
      candidateTimingOmitted: candidateTiming != nil,
      previousTimingSidecar: nil)
    var protectedTimingLocks: [(rowID: UUID, attemptID: UUID)] = []
    func releaseProtectedTimingLocks() async {
      guard !protectedTimingLocks.isEmpty else { return }
      let locks = protectedTimingLocks
      protectedTimingLocks.removeAll()
      for entry in locks {
        await deps.releasePendingTranscriptTimingLock(entry.rowID, entry.attemptID)
      }
    }

    func failCommit(loggedError: any Error) async {
      await releaseProtectedTimingLocks()
      deps.log("meeting commit receipt save failed error=\(type(of: loggedError))")
      // Read again: a deletion mark or a rename during the save stays.
      guard isStillOwned(meetingID), var failed = live[meetingID] else { return }
      failed.state = .failed
      failed.failureCode = "commit_failed"
      if await persist(failed) {
        endAttempt(
          failed, outcome: .failed, result: result,
          gapCount: result.failedPieces + MeetingDamagedAudio.markerCount(missingAudio),
          processingSeconds: Date().timeIntervalSince(started))
      }
    }

    do {
      try await writer.run { [write = deps.writeCommitReceipt] in try write($0, receipt) }
    } catch {
      await failCommit(loggedError: error)
      return
    }

    var canOverwritePrimaryCompanion = true
    var prevHadOriginalPendingJournal = false
    var prevHadPrimaryForPrev = false
    var prevHadPreviousFile = false
    var prevHadGenArchiveForPrev = false
    var wrotePreviousCompanionThisPass = false
    var wrotePreviousJournalThisPass = false
    if let prevGen = previousGeneration, let prevTiming = previousPendingTiming {
      prevHadOriginalPendingJournal = await deps.hasPendingTranscriptTimingJournal(
        finished.transcriptID, prevGen)
      guard isStillOwned(meetingID) else {
        await releaseProtectedTimingLocks()
        return
      }
      let prevDiskCopies = try? await writer.run { store -> (Bool, Bool, Bool) in
        let primaryMatchesPrev =
          store.loadTranscriptReplacementTiming(meeting: meetingID)?.timing(forGeneration: prevGen)
          != nil
        let prevFileExists = FileManager.default.fileExists(
          atPath: store.transcriptReplacementPreviousTimingURL(for: meetingID).path)
        let genArchiveExists = FileManager.default.fileExists(
          atPath: store.transcriptReplacementTimingURL(for: meetingID, generation: prevGen).path)
        return (primaryMatchesPrev, prevFileExists, genArchiveExists)
      }
      prevHadPrimaryForPrev = prevDiskCopies?.0 ?? false
      prevHadPreviousFile = prevDiskCopies?.1 ?? false
      prevHadGenArchiveForPrev = prevDiskCopies?.2 ?? false

      let prevCompanion = MeetingTranscriptReplacementTiming(
        meetingID: meetingID,
        candidateGeneration: prevGen,
        candidateTimingSidecar: prevTiming,
        previousGeneration: prevGen,
        previousTimingSidecar: prevTiming)
      do {
        try await writer.run { [write = deps.writeCommitPreviousTiming] in
          try write($0, prevCompanion)
        }
        wrotePreviousCompanionThisPass = !prevHadPreviousFile
      } catch {
        deps.log(
          "meeting previous companion timing write failed; falling back to journal error=\(type(of: error))"
        )
        await deps.savePendingTranscriptTiming(
          meetingID, finished.transcriptID, prevGen, prevTiming)
        protectedTimingLocks.append((finished.transcriptID, prevGen))
        guard isStillOwned(meetingID) else {
          await releaseProtectedTimingLocks()
          return
        }
        if !prevHadOriginalPendingJournal {
          wrotePreviousJournalThisPass = await deps.hasPendingTranscriptTimingJournal(
            finished.transcriptID, prevGen)
        }
        let hasConfirmedBackupOffPrimary =
          prevHadPreviousFile || prevHadGenArchiveForPrev || prevHadOriginalPendingJournal
          || wrotePreviousJournalThisPass
        if prevHadPrimaryForPrev && !hasConfirmedBackupOffPrimary {
          canOverwritePrimaryCompanion = false
        }
      }
    } else if hasUnreadablePreviousPendingTiming, let prevGen = previousGeneration {
      let preservedAndSafeToOverwrite =
        (try? await writer.run { store in
          let movedOrArchived = try store.preserveTranscriptReplacementTiming(
            meeting: meetingID, forGeneration: prevGen)
          let primaryStillExists = FileManager.default.fileExists(
            atPath: store.transcriptReplacementTimingURL(for: meetingID).path)
          return movedOrArchived || !primaryStillExists
        }) ?? false
      canOverwritePrimaryCompanion = preservedAndSafeToOverwrite
    } else {
      _ = try? await writer.run {
        try $0.clearArchivedTranscriptReplacementTimings(meeting: meetingID)
      }
    }

    var hasCompanionTimingFile = false
    var wroteCandidateJournalThisPass = false
    if let candidateTiming {
      var fellBackToJournal = !canOverwritePrimaryCompanion
      if canOverwritePrimaryCompanion {
        let candidateCompanion = MeetingTranscriptReplacementTiming(
          meetingID: meetingID,
          candidateGeneration: result.resolved.attemptID,
          candidateTimingSidecar: candidateTiming)
        do {
          try await writer.run { [write = deps.writeCommitTiming] in
            try write($0, candidateCompanion)
          }
          hasCompanionTimingFile = true
        } catch {
          deps.log(
            "meeting companion timing write failed; falling back to journal error=\(type(of: error))"
          )
          fellBackToJournal = true
        }
      }
      if fellBackToJournal {
        await deps.savePendingTranscriptTiming(
          meetingID, finished.transcriptID, result.resolved.attemptID, candidateTiming)
        protectedTimingLocks.append((finished.transcriptID, result.resolved.attemptID))
        guard isStillOwned(meetingID) else {
          await releaseProtectedTimingLocks()
          return
        }
        wroteCandidateJournalThisPass = await deps.hasPendingTranscriptTimingJournal(
          finished.transcriptID, result.resolved.attemptID)
      }
    } else if canOverwritePrimaryCompanion {
      _ = try? await writer.run { try $0.clearTranscriptReplacementTiming(meeting: meetingID) }
    }
    let overwrotePrimaryCompanionThisPass =
      hasCompanionTimingFile || (candidateTiming == nil && canOverwritePrimaryCompanion)
    let canReclaimDuplicatePreviousCompanion =
      wrotePreviousCompanionThisPass
      && (prevHadOriginalPendingJournal || prevHadGenArchiveForPrev
        || (prevHadPrimaryForPrev && !overwrotePrimaryCompanionThisPass))
    let canReclaimDuplicatePreviousJournal =
      wrotePreviousJournalThisPass
      && (prevHadPreviousFile || prevHadGenArchiveForPrev
        || (prevHadPrimaryForPrev && !overwrotePrimaryCompanionThisPass))
    // The summary decision (R48), taken before the ready barrier so an owed summary is durable
    // before the meeting is ready: a quit right after the barrier never loses it (the relaunch
    // finishes it). Written either way, so an older mark never outlives a decision not to.
    // #3973 C2 (plan §3 item 6): only a first transcript schedules a summary. A replacement
    // keeps the existing summary, which its new transcript generation marks out of date; Write
    // again replaces it.
    let summaryPlan: MeetingEndedTelemetry.SummaryPlan =
      previousGeneration == nil ? (summaries?.decide() ?? .off) : .notApplicable
    // A summary still being written over the previous transcript (Transcribe again) ends and
    // settles first: it clears its own owed mark and sends its one row before the new decision
    // writes the new mark, so it can never clear the new one (whole-diff review r1 F1).
    await summaries?.settleBeforeNewTranscript(meetingID)
    // Whether the owed mark is on disk. If it could not be written, nothing durable would let a
    // quit-interrupted attempt resume, so none starts: the failure is settled in the same turn as
    // `meeting.ended` (one `failed` row) and the Summary tab offers Write again. If an older mark
    // could not be cleared, that earlier attempt is still owed and a relaunch settles it (one
    // row); the new decision is still the one `meeting.ended` reports.
    var owedOnDisk = false
    if summaries != nil {
      let wrote = await documents.setSummaryPending(meetingID, summaryPlan == .scheduled)
      owedOnDisk = wrote && summaryPlan == .scheduled
      if !wrote { deps.log("meeting summary mark write failed plan=\(summaryPlan.rawValue)") }
    }
    // Read after that wait: a deletion mark or a rename during it stays.
    guard isStillOwned(meetingID), var ready = live[meetingID] else {
      await releaseProtectedTimingLocks()
      return
    }
    ready.state = .ready
    // #3973 C2: the ready barrier commits this attempt as the shown transcript's generation.
    ready.commitAttempt(result.resolved)
    ready.speakerOutcomes = result.speakerOutcomes
    ready.echoTurnIDs = result.composition.echoTurnIDs
    ready.failureCode =
      !missingAudio.isEmpty ? "audio_damaged" : (result.failedPieces > 0 ? "pieces_failed" : nil)
    // History keeps the previous row, paired with its own facts, until the new one is published.
    // A newer committed attempt supersedes any earlier pending timing-only retry.
    timingOnlyPendingReceipts.removeValue(forKey: meetingID)
    unpublishedReceipts[meetingID] = receipt
    unresolvedReceipts.insert(meetingID)
    // Hold the settlement fence across the first persist, any ENOSPC reclaim retry, and
    // `settleAfterFailedBarrier` so concurrent rename/AI-title edits cannot race in between (#5044).
    settlingCommits[meetingID] = []
    var readyFenceReleased = false
    func releaseReadyFence() {
      guard !readyFenceReleased else { return }
      readyFenceReleased = true
      let waiters = settlingCommits.removeValue(forKey: meetingID) ?? []
      for waiter in waiters { waiter.resume() }
    }
    defer { releaseReadyFence() }

    // The ready write (file and directory synced) is the barrier before progress is cleared. A
    // failed write is no proof the file is unchanged: the record on disk decides. Suppress the
    // transient failure notice while candidate timing can be reclaimed for an ENOSPC retry (#5044).
    let hasCandidateTimingToReclaim =
      (hasCompanionTimingFile && candidateTiming != nil)
      || wroteCandidateJournalThisPass
      || canReclaimDuplicatePreviousCompanion
      || canReclaimDuplicatePreviousJournal
    var readyPersisted = await persist(ready, notifyFailure: !hasCandidateTimingToReclaim)
    let initialPersistError = readyPersisted ? nil : persistence.lastSaveError(for: meetingID)
    var reclaimedCandidateTiming = false
    var retriedReadyPersist = false
    if !readyPersisted,
      let persistError = initialPersistError,
      TranscriptTimingStore.isOutOfSpaceError(persistError),
      hasCandidateTimingToReclaim
    {
      let onDiskGen = (try? await writer.run { try $0.load(id: meetingID) })?
        .committedTranscriptGeneration
      if onDiskGen != receipt.candidate.generation {
        var reclaimedAnySpace = false
        if hasCompanionTimingFile {
          let removed =
            (try? await writer.run { try $0.clearTranscriptReplacementTiming(meeting: meetingID) })
            ?? false
          if removed {
            hasCompanionTimingFile = false
            reclaimedAnySpace = true
            reclaimedCandidateTiming = true
          }
        }
        if wroteCandidateJournalThisPass {
          let candidateLocks = protectedTimingLocks.filter {
            $0.attemptID == result.resolved.attemptID
          }
          protectedTimingLocks.removeAll { $0.attemptID == result.resolved.attemptID }
          if candidateLocks.isEmpty {
            await deps.discardPendingTranscriptTiming(
              finished.transcriptID, result.resolved.attemptID)
          } else {
            for entry in candidateLocks {
              await deps.discardPendingTranscriptTiming(entry.rowID, entry.attemptID)
            }
          }
          wroteCandidateJournalThisPass = false
          reclaimedAnySpace = true
          reclaimedCandidateTiming = true
        }
        if canReclaimDuplicatePreviousCompanion {
          let removedPrev =
            (try? await writer.run {
              try $0.clearTranscriptReplacementPreviousTiming(meeting: meetingID)
            }) ?? false
          if removedPrev { reclaimedAnySpace = true }
        }
        if canReclaimDuplicatePreviousJournal, let prevGen = previousGeneration {
          let prevLocks = protectedTimingLocks.filter {
            $0.rowID == finished.transcriptID && $0.attemptID == prevGen
          }
          protectedTimingLocks.removeAll {
            $0.rowID == finished.transcriptID && $0.attemptID == prevGen
          }
          for entry in prevLocks {
            await deps.discardPendingTranscriptTiming(entry.rowID, entry.attemptID)
            reclaimedAnySpace = true
          }
        }
        if reclaimedAnySpace {
          guard isStillOwned(meetingID), var refreshedReady = live[meetingID] else {
            releaseReadyFence()
            await releaseProtectedTimingLocks()
            return
          }
          refreshedReady.state = .ready
          refreshedReady.commitAttempt(result.resolved)
          refreshedReady.speakerOutcomes = result.speakerOutcomes
          refreshedReady.echoTurnIDs = result.composition.echoTurnIDs
          refreshedReady.failureCode =
            !missingAudio.isEmpty
            ? "audio_damaged" : (result.failedPieces > 0 ? "pieces_failed" : nil)
          ready = refreshedReady
          retriedReadyPersist = true
          readyPersisted = await persist(ready)
        }
      }
    }
    if !readyPersisted {
      guard
        await settleAfterFailedBarrier(
          receipt,
          inMemoryPreviousTiming: previousPendingTiming)
      else {
        if !retriedReadyPersist, hasCandidateTimingToReclaim, let initialPersistError {
          persistence.reportFailure(initialPersistError)
        }
        releaseReadyFence()
        unpublishedReceipts[meetingID] = nil
        await releaseProtectedTimingLocks()
        return
      }
      // The write landed and only its report failed: the adopted record is committed.
      ready = live[meetingID] ?? ready
    }
    releaseReadyFence()
    // #3973: the transcript now replaces this meeting's live words. A failed, cancelled or
    // uncommitted pass keeps them.
    deps.liveWords?.transcriptReady(meetingID: meetingID)
    // The attempt ends at the ready barrier, in the same main-actor turn: a deletion during the
    // checkpoint clear below finds no open attempt, so it never reports the ready meeting as
    // deleted before ready.
    let outcome: MeetingEndedTelemetry.Outcome =
      ready.wasInterrupted == true
      ? .interruptedReady
      : (result.failedPieces > 0 || !missingAudio.isEmpty ? .readyWithGaps : .ready)
    // #4013 chunk 12B: its `meeting.ended` row waits for the History publication below, which
    // says what naming achieved in the row written; the attempt itself is closed now.
    let attemptID = result.resolved.attemptID
    if let frozen = closeAttempt(
      ready, outcome: outcome, result: result,
      gapCount: result.failedPieces + MeetingDamagedAudio.markerCount(missingAudio),
      processingSeconds: Date().timeIntervalSince(started), summaryPlan: summaryPlan)
    {
      pendingEnded[meetingID] = PendingEnded(attemptID: attemptID, event: frozen)
    }
    // A deletion meanwhile removes the folder, receipt included, and the row.
    let published =
      isStillOwned(meetingID)
      ? await publishCommitted(
        receipt, naming: Self.namingPass(result: result, record: ready), settling: attemptID,
        inMemoryCandidateTiming: reclaimedCandidateTiming ? nil : candidateTiming,
        reclaimedTimingForSpace: reclaimedCandidateTiming)
      : nil
    if published != nil || !isStillOwned(meetingID) {
      await releaseProtectedTimingLocks()
    }
    // The plain row already stands on its own. Optional correction cannot hold a relaunch.
    committing = false
    // Published rows settled it with their summary; anything else reports no naming.
    settleEnded(meetingID, attemptID: attemptID, speakerNaming: nil)
    if let published, let wordLookups,
      !hasUnresolvedTranscriptReceipt(meetingID),
      isStillOwned(meetingID)
    {
      let canCorrect: @MainActor () -> Bool = { [weak self] in
        guard let self else { return false }
        return self.isStillOwned(meetingID) && self.processing?.meetingID == meetingID
          && self.records[meetingID]?.committedTranscriptGeneration == attemptID
      }
      await deps.correctTranscript(published, wordLookups, canCorrect) { [weak self] waiting in
        if canCorrect() { self?.processing?.waitingForDictation = waiting }
      }
      processing?.waitingForDictation = false
    }
    guard isStillOwned(meetingID) else { return }
    if summaryPlan == .scheduled {
      if !owedOnDisk {
        summaries?.settleUnwritableMark(meetingID)
      } else if published != nil {
        // A first transcript's summary starts once its row is in History. An unpublished one
        // stays owed; the next launch publishes the row, then resumes the summary.
        summaries?.startOwed(meetingID)
      }
    } else if published != nil {
      noteSender?.contentReady(meetingID)
    }

    do {
      try await writer.run { _ in try checkpoints.clear() }
    } catch {
      deps.log("meeting checkpoint clear failed error=\(type(of: error))")
    }
  }

  /// #3973 C2: publishes a committed receipt's History row, then clears the receipt. Nil
  /// (receipt kept, storage failure shown) when the row could not be written: History keeps
  /// the previous row with its own facts, and the next launch publishes again.
  ///
  /// At launch the row may already be published (only the receipt's removal failed) and since
  /// edited, such as its speaker names. A History file that already holds this generation is
  /// kept, not rewritten from the receipt; one that cannot be read publishes nothing.
  ///
  /// #4013 chunk 12B: `settling` is the attempt whose `meeting.ended` row waits on this
  /// publication; it is settled with the naming summary the History write returned as soon as
  /// the row is written, before the receipt is cleared.
  private func publishCommitted(
    _ receipt: MeetingTranscriptReplacement, atLaunch: Bool = false,
    naming: SpeakerNamingPass? = nil, settling attemptID: UUID? = nil,
    inMemoryCandidateTiming: TranscriptTimingSidecar? = nil,
    reclaimedTimingForSpace: Bool = false
  ) async -> Transcript? {
    let meetingID = receipt.meetingID
    let published: Transcript
    var candidateTimingReclaimed = reclaimedTimingForSpace
    var didReclaimHistorySpace = false
    do {
      let held = atLaunch ? try await deps.durableHistoryRow(receipt.candidateRow.id) : nil
      // A deletion that began during the read owns the row now. Checked in the same main-actor
      // turn the save is admitted to History's queue, so a later deletion's removal runs after it.
      guard isStillOwned(meetingID) else { return nil }
      if let held, held.meetingTranscriptGeneration == receipt.candidate.generation {
        published = held
        if let attemptID { settleEnded(meetingID, attemptID: attemptID, speakerNaming: nil) }
      } else {
        let saved: (row: Transcript, naming: SpeakerNamingSummary?)
        do {
          saved = try await deps.saveTranscript(receipt.candidateRow, naming)
        } catch let saveError
          where !didReclaimHistorySpace && TranscriptTimingStore.isOutOfSpaceError(saveError)
        {
          let clearedCandidate =
            (try? await writer.run { try $0.clearTranscriptReplacementTiming(meeting: meetingID) })
            ?? false
          let clearedPrevious =
            (try? await writer.run {
              try $0.clearArchivedTranscriptReplacementTimings(meeting: meetingID)
            }) ?? false
          let clearedCompanion = clearedCandidate || clearedPrevious
          await deps.discardPendingTranscriptTiming(
            receipt.candidateRow.id, receipt.candidate.generation)
          if let prevGen = receipt.previous?.generation {
            await deps.discardPendingTranscriptTiming(receipt.candidateRow.id, prevGen)
          }
          guard
            clearedCompanion || receipt.previous?.generation != nil
              || (!candidateTimingReclaimed
                && (inMemoryCandidateTiming != nil || receipt.candidateTimingOmitted))
          else {
            throw saveError
          }
          didReclaimHistorySpace = true
          candidateTimingReclaimed = true
          guard isStillOwned(meetingID) else { return nil }
          saved = try await deps.saveTranscript(receipt.candidateRow, naming)
        }
        published = saved.row
        if let attemptID {
          settleEnded(meetingID, attemptID: attemptID, speakerNaming: saved.naming)
        }
      }
    } catch {
      deps.log("meeting history publish failed error=\(type(of: error))")
      notice = .storageFailed
      return nil
    }
    unpublishedReceipts[meetingID] = nil
    // Keep any existing timing sidecar removal/write under the shared lock in sync before clearing
    // `transcript-replacement.json`. On timing-only failure, retain both the receipt on disk and
    // `timingOnlyPendingReceipts` while keeping Custom Words and `Transcribe again` unblocked (#5044).
    let attemptID = receipt.candidate.generation
    var companionTimingUnreadable = false
    var companionCandidateTiming: TranscriptTimingSidecar?
    if !candidateTimingReclaimed, inMemoryCandidateTiming == nil,
      receipt.candidateTimingSidecar == nil
    {
      let status =
        (try? await writer.run {
          $0.loadTranscriptReplacementTimingStatus(meeting: meetingID, forGeneration: attemptID)
        }) ?? .unreadable
      switch status {
      case .sidecar(let sidecar):
        companionCandidateTiming = sidecar
      case .unreadable:
        companionTimingUnreadable = true
      case .none, .invalid:
        break
      }
    }
    if companionTimingUnreadable {
      timingOnlyPendingReceipts[meetingID] = PendingTimingSettlement(
        rowID: published.id, attemptID: attemptID,
        receiptCandidateGeneration: receipt.candidate.generation,
        source: .reloadCompanion(candidateTimingOmitted: receipt.candidateTimingOmitted))
      unresolvedReceipts.insert(meetingID)
      deps.log("meeting companion timing unreadable; retaining receipt for timing-only retry")
      return published
    }
    let candidateTiming =
      candidateTimingReclaimed
      ? nil
      : ((companionCandidateTiming ?? receipt.candidateTimingSidecar) ?? inMemoryCandidateTiming)?
        .withAttemptID(attemptID)
    if candidateTiming != nil || (!receipt.candidateTimingOmitted && !candidateTimingReclaimed) {
      do {
        try await deps.settleTranscriptTiming(published.id, attemptID, candidateTiming)
      } catch {
        timingOnlyPendingReceipts[meetingID] = PendingTimingSettlement(
          rowID: published.id, attemptID: attemptID,
          receiptCandidateGeneration: receipt.candidate.generation,
          source: .sidecar(candidateTiming))
        deps.log("meeting timing sidecar settle failed error=\(type(of: error))")
        return published
      }
    } else if !candidateTimingReclaimed {
      await deps.retryPendingTranscriptTiming(published.id)
    } else {
      // Text-only replacement after reclaiming candidate timing on ENOSPC: unlink any obsolete
      // sidecar from a prior generation using the newly durable `attemptID` (0 disk blocks) (#5044).
      do {
        try await deps.settleTranscriptTiming(published.id, attemptID, nil)
      } catch {
        deps.log("meeting obsolete timing sidecar clear failed error=\(type(of: error))")
      }
    }
    do {
      try await writer.run { try $0.clearTranscriptReplacement(meeting: meetingID) }
      unresolvedReceipts.remove(meetingID)
      timingOnlyPendingReceipts.removeValue(forKey: meetingID)
    } catch {
      // History is right; the next launch publishes the same row again and clears it.
      deps.log("meeting commit receipt clear failed error=\(type(of: error))")
    }
    await retryPendingTimingSettlements(excluding: meetingID)
    return published
  }

  /// #3973 C2: a ready write failed, which proves nothing about the file. The record is read
  /// back. One that committed the candidate (the write landed and only its report failed) is
  /// adopted as the durable copy, so no later edit writes the older record back over it, and
  /// the commit goes on (true). One that did not means nothing was committed: the receipt is
  /// removed and Transcribe again works as before (false). One that cannot be read keeps the
  /// receipt and blocks Transcribe again for the next launch, which decides from the file.
  ///
  /// Edits that build on the live copy (rename, AI title) wait for it (`waitForCommitSettlement`):
  /// live has rolled back to the earlier record, so one written meanwhile could put that record
  /// back over a commit that landed. Set in the same main-actor turn the ready write failed in;
  /// the read is queued on the file writer after every write already sent, so it sees them.
  private func settleAfterFailedBarrier(
    _ receipt: MeetingTranscriptReplacement, inMemoryPreviousTiming: TranscriptTimingSidecar? = nil
  ) async -> Bool {
    let meetingID = receipt.meetingID
    let ownsFence = settlingCommits[meetingID] == nil
    if ownsFence { settlingCommits[meetingID] = [] }
    defer {
      if ownsFence {
        let waiters = settlingCommits.removeValue(forKey: meetingID) ?? []
        for waiter in waiters { waiter.resume() }
      }
    }
    guard let onDisk = try? await writer.run({ try $0.load(id: meetingID) }) else {
      deps.log("meeting commit unsettled; next launch reconciles")
      unknownCommits.insert(meetingID)
      notice = .storageFailed
      return false
    }
    if onDisk.committedTranscriptGeneration == receipt.candidate.generation {
      persistence.adoptSettled(onDisk, for: meetingID)
      publish()
      return true
    }
    var preservedUnsettledTiming = false
    if let prevGen = onDisk.committedTranscriptGeneration,
      receipt.previous?.generation == prevGen
    {
      let companionLoad: MeetingStore.ReplacementTimingSidecarLoad =
        (receipt.previousTimingSidecar == nil && inMemoryPreviousTiming == nil)
        ? ((try? await writer.run {
          $0.loadTranscriptReplacementTimingStatus(meeting: meetingID, forGeneration: prevGen)
        }) ?? .unreadable)
        : .none
      let companionSidecar: TranscriptTimingSidecar? =
        if case .sidecar(let loaded) = companionLoad { loaded } else { nil }
      if let prevTiming =
        ((companionSidecar ?? receipt.previousTimingSidecar)
        ?? inMemoryPreviousTiming)?.withAttemptID(prevGen)
      {
        do {
          try await deps.settleTranscriptTiming(onDisk.transcriptID, prevGen, prevTiming)
        } catch {
          preservedUnsettledTiming = true
          timingOnlyPendingReceipts[meetingID] = PendingTimingSettlement(
            rowID: onDisk.transcriptID, attemptID: prevGen,
            receiptCandidateGeneration: receipt.candidate.generation,
            source: .sidecar(prevTiming))
          unresolvedReceipts.insert(meetingID)
          deps.log("meeting previous timing sidecar settle failed error=\(type(of: error))")
        }
      } else if case .unreadable = companionLoad {
        preservedUnsettledTiming = true
        timingOnlyPendingReceipts[meetingID] = PendingTimingSettlement(
          rowID: onDisk.transcriptID, attemptID: prevGen,
          receiptCandidateGeneration: receipt.candidate.generation,
          source: .reloadCompanion(candidateTimingOmitted: true))
        unresolvedReceipts.insert(meetingID)
        deps.log("meeting previous companion timing unreadable; retaining receipt for retry")
      }
    }
    if !preservedUnsettledTiming {
      await deps.discardPendingTranscriptTiming(
        receipt.candidateRow.id, receipt.candidate.generation)
      do {
        try await writer.run { try $0.clearTranscriptReplacement(meeting: meetingID) }
        unresolvedReceipts.remove(meetingID)
        timingOnlyPendingReceipts.removeValue(forKey: meetingID)
      } catch {
        deps.log("meeting commit receipt clear failed error=\(type(of: error))")
        notice = .storageFailed
      }
    }
    return false
  }

  /// Retries any in-session companion timing sidecar writes that failed earlier without blocking
  /// relaunch recovery or re-transcription (#5044).
  func retryPendingTimingSettlements(
    excluding skippedID: UUID? = nil, only targetID: UUID? = nil
  ) async {
    let pendingIDs = Array(timingOnlyPendingReceipts.keys)
    for meetingID in pendingIDs
    where meetingID != skippedID && (targetID == nil || meetingID == targetID) {
      guard let entry = timingOnlyPendingReceipts[meetingID],
        unpublishedReceipts[meetingID] == nil, isStillOwned(meetingID),
        !(committing && processing?.meetingID == meetingID)
      else {
        continue
      }
      do {
        switch entry.source {
        case .sidecar(let sidecar):
          try await deps.settleTranscriptTiming(entry.rowID, entry.attemptID, sidecar)
        case .reloadCompanion(let candidateTimingOmitted):
          let status =
            (try? await writer.run {
              $0.loadTranscriptReplacementTimingStatus(
                meeting: meetingID, forGeneration: entry.attemptID)
            }) ?? .unreadable
          switch status {
          case .unreadable:
            deps.log("meeting companion timing retry still unreadable id=\(meetingID.uuidString)")
            continue
          case .sidecar(let loaded):
            try await deps.settleTranscriptTiming(
              entry.rowID, entry.attemptID, loaded.withAttemptID(entry.attemptID))
          case .none, .invalid:
            if !candidateTimingOmitted {
              try await deps.settleTranscriptTiming(entry.rowID, entry.attemptID, nil)
            } else {
              await deps.retryPendingTranscriptTiming(entry.rowID)
            }
          }
        }
        guard timingOnlyPendingReceipts[meetingID]?.attemptID == entry.attemptID,
          timingOnlyPendingReceipts[meetingID]?.receiptCandidateGeneration
            == entry.receiptCandidateGeneration,
          unpublishedReceipts[meetingID] == nil,
          !(committing && processing?.meetingID == meetingID)
        else { continue }
        try await writer.run { store in
          if case .receipt(let onDisk) = store.loadTranscriptReplacement(meeting: meetingID),
            onDisk.candidate.generation == entry.receiptCandidateGeneration
          {
            try store.clearTranscriptReplacement(meeting: meetingID)
          }
        }
        if timingOnlyPendingReceipts[meetingID]?.attemptID == entry.attemptID,
          timingOnlyPendingReceipts[meetingID]?.receiptCandidateGeneration
            == entry.receiptCandidateGeneration,
          unpublishedReceipts[meetingID] == nil
        {
          timingOnlyPendingReceipts.removeValue(forKey: meetingID)
          unresolvedReceipts.remove(meetingID)
        }
      } catch {
        deps.log("meeting timing sidecar retry failed error=\(type(of: error))")
      }
    }
  }

  /// #3973 C2: waits while the meeting's failed ready write is being settled
  /// (`settleAfterFailedBarrier`).
  private func waitForCommitSettlement(_ meetingID: UUID) async {
    while settlingCommits[meetingID] != nil {
      await withCheckedContinuation { settlingCommits[meetingID, default: []].append($0) }
    }
  }

  /// #3973 C2: whether the meeting's commit receipt is not settled in this session.
  func isCommitReceiptPending(_ meetingID: UUID) -> Bool { unresolvedReceipts.contains(meetingID) }

  /// Whether `meetingID` currently has an unsettled companion timing sidecar awaiting retry (#5044).
  func hasPendingTimingSettlement(for meetingID: UUID) -> Bool {
    timingOnlyPendingReceipts[meetingID] != nil
  }

  /// Whether a meeting has an unresolved transcript receipt that still blocks further meeting
  /// operations (distinct from timing-only companion settlement retry receipts) (#5044).
  private func hasUnresolvedTranscriptReceipt(_ meetingID: UUID) -> Bool {
    unresolvedReceipts.contains(meetingID) && timingOnlyPendingReceipts[meetingID] == nil
  }

  /// Whether a meeting's `.timing-recovery` journal is still needed for this launch or for an
  /// active/current transcript generation and must not be discarded as stale (#5044).
  func isTimingJournalProtected(meetingID: UUID, rowID: UUID, attemptID: UUID?) -> Bool {
    guard launchReceiptReplayCompleted else { return true }
    if unpublishedReceipts[meetingID] != nil || unresolvedReceipts.contains(meetingID)
      || unknownCommits.contains(meetingID)
    {
      return true
    }
    if committing && processing?.meetingID == meetingID { return true }
    if let record = live[meetingID], !record.deletionRequested, record.transcriptID == rowID,
      let attemptID, record.committedTranscriptGeneration == attemptID
    {
      return true
    }
    return false
  }

  /// #3973 C2: the previous generation's History facts while a committed transcript is not
  /// yet published (`MeetingHistoryInfo.paired(with:previous:)`).
  func historyPrevious(_ meetingID: UUID) -> MeetingHistoryInfo.Previous? {
    guard let previous = unpublishedReceipts[meetingID]?.previous else { return nil }
    return MeetingHistoryInfo.Previous(
      generation: previous.generation, echoTurnIDs: Set(previous.echoTurnIDs),
      speakerOutcomes: previous.speakerOutcomes)
  }

  /// False once the meeting is being deleted (or durably marked for it) or the app is quitting: a
  /// late step then writes nothing. Synchronous, so no deletion can land between this check and
  /// the cache update of the write after it.
  ///
  /// The mark is read from the durable copy, not `live` (#4102 cloud review): Delete All's mark
  /// sits in `live` while it is awaited, and a step that gave up on it would strand the meeting
  /// if the mark then failed or was withdrawn. A step that carries on writes on the live copy,
  /// mark included, so a mark that lands that way still deletes the meeting (`persist`).
  private func isStillOwned(_ meetingID: UUID) -> Bool {
    // A meeting whose deletion already finished is gone from `records`: not owned either.
    guard let record = records[meetingID] else { return false }
    return !quitting && !deleting.contains(meetingID) && !record.deletionRequested
  }

  /// The saved speaker evidence as a pass receives it. A failure to read is unusable evidence,
  /// never a failed pass: naming then leaves the fallback labels.
  private func callSpeakerEvidenceForPass(_ meetingID: UUID) async -> MeetingCallSpeakerEvidence {
    let load: MeetingStore.CallSpeakersLoad
    do {
      load = try await writer.loadCallSpeakers(meeting: meetingID)
    } catch {
      deps.log("meeting call speakers read failed error=\(type(of: error))")
      return .unusable(.unreadable)
    }
    switch load {
    case .usable(let log): return .usable(log)
    case .absent: return .absent
    case .unusable(let reason):
      switch reason {
      case .unreadable: return .unusable(.unreadable)
      case .tooLarge: return .unusable(.tooLarge)
      case .newerFormat: return .unusable(.newerFormat)
      case .invalid: return .unusable(.invalid)
      }
    }
  }

  /// The History row a finished meeting is saved as (R5, R19). Always `.labeled` so History keeps
  /// the turns; the truthful per-track outcome lives in the meeting record.
  ///
  /// #4013 chunk 12A: the pass's proposed names replace the display names of the speakers they
  /// were proposed for, marked `.auto`; nothing else about the composition changes. The user's
  /// own names are applied later, by the durable History write.
  static func transcript(for record: MeetingRecord, result: MeetingTranscriptionJob.Result)
    -> Transcript
  {
    let composition = result.composition
    var names = composition.speakerNames
    var sources: [String: SpeakerNameSource] = [:]
    let present = Set(composition.turns.map(\.speakerId))
    for (speaker, name) in result.naming?.result.proposals ?? [:] where present.contains(speaker) {
      names[speaker] = name
      sources[speaker] = .auto
    }
    return Transcript(
      id: record.transcriptID, text: composition.text, duration: result.audioSeconds,
      processingTime: result.processingSeconds,
      backendType: result.resolved.resolvedEngine.backendType, createdAt: record.createdAt,
      speakerAnalysis: composition.turns.isEmpty
        ? nil : .labeled(count: max(1, composition.speakerCount)),
      speakerNames: composition.turns.isEmpty ? nil : names,
      turns: composition.turns.isEmpty ? nil : composition.turns,
      speakerNameSources: composition.turns.isEmpty || sources.isEmpty ? nil : sources,
      meetingID: record.id, meetingTranscriptAttemptID: result.resolved.attemptID)
  }

  #if DEBUG
    /// A fixture uses the local after-recording job without entering the live
    /// capture or automatic summary flows. Nothing is visible until its audio,
    /// ready record and History receipt are complete.
    func importFixture(
      _ fixture: DevControlMeetingFixture, meetingID: UUID
    ) async throws -> MeetingRecord {
      guard phase == .idle, !quitting, !importingFixture, queueTask == nil,
        launchTask == nil, processing == nil, job == nil, !committing
      else { throw DevControlMeetingFixture.InputError.busy }
      importingFixture = true
      fileWorkInFlight += 1
      workChanged()
      defer {
        job = nil
        processingResolution = nil
        if processing?.meetingID == meetingID { releaseProcessingClaim() }
        fileWorkInFlight -= 1
        importingFixture = false
        workChanged()
        startQueueIfNeeded()
      }

      let engine = deps.meetingTranscriptEngine()
      let language = deps.meetingLanguage()
      let lookups = fixture.transcriptURL == nil ? deps.liveVocabulary().lookups : nil
      let lease = try await writer.run { try $0.fixtureStagingStore(for: meetingID) }
      let staging = lease.store
      do {
        let folder = staging.folder(for: meetingID)
        let audio = try await Task.detached(priority: .utility) {
          try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
          let segments = try await fixture.writeAudio(meetingID: meetingID, folder: folder)
          let duration = segments.last?.endMs ?? 0
          let composition = try fixture.composition(durationMs: duration)
          return (segments: segments, duration: duration, composition: composition)
        }.value
        guard !quitting else { throw CancellationError() }
        let endedAt = Date()
        var record = MeetingRecord(
          id: meetingID, title: fixture.title,
          createdAt: endedAt.addingTimeInterval(-Double(audio.duration) / 1_000),
          engine: engine, trackStatus: [.microphone: .captured, .callSound: .off])
        record.transcriptLanguageMode = language
        record.segments[.microphone] = audio.segments
        record.endedAt = endedAt
        let row: Transcript
        let timing: TranscriptTimingSidecar?
        if let composition = audio.composition {
          let generation = UUID()
          record.committedTranscriptAttemptID = generation
          record.speakerOutcomes[.microphone] = composition.speakerCount == 1 ? .single : .labeled
          row = Transcript(
            id: record.transcriptID, text: composition.text,
            duration: Double(audio.duration) / 1_000, backendType: record.engine.backendType,
            createdAt: record.createdAt, speakerAnalysis: .labeled(count: composition.speakerCount),
            speakerNames: composition.speakerNames, turns: composition.turns, meetingID: meetingID,
            meetingTranscriptAttemptID: generation)
          timing = nil
        } else {
          // Settings must see the same owned pass before it can remove a model.
          processing = Processing(meetingID: meetingID, stage: nil)
          workChanged()
          let attempt = record.attemptFromStartValues(supports: deps.engineSupportsLanguage)
          guard let resolution = await deps.resolveEngine(attempt) else {
            throw DevControlMeetingFixture.InputError.engine
          }
          guard !quitting else { throw CancellationError() }
          let track = await Task.detached(priority: .utility) {
            MeetingTrackAudio(segments: audio.segments, in: folder)
          }.value
          guard !track.isEmpty, track.problems.isEmpty else {
            throw DevControlMeetingFixture.InputError.audio
          }
          guard !quitting else { throw CancellationError() }
          processingResolution = resolution
          let pass = deps.makeJob(resolution)
          job = pass
          let result = try await pass.run(
            tracks: [.microphone: track], microphoneCopy: .raw(nil),
            language: resolution.effectiveLanguage, checkpoint: nil,
            missingAudio: [:], callSpeakers: .absent,
            onStage: { [weak self] stage in self?.processing?.stage = stage }, attempt: attempt)
          guard !quitting else { throw CancellationError() }
          record.commitAttempt(result.resolved)
          record.speakerOutcomes = result.speakerOutcomes
          record.echoTurnIDs = result.composition.echoTurnIDs
          if result.failedPieces > 0 { record.failureCode = "pieces_failed" }
          row = Self.transcript(for: record, result: result)
          timing = result.composition.timingSidecar?.withAttemptID(result.resolved.attemptID)
        }
        record.state = .ready
        let ready = record
        guard let generation = ready.committedTranscriptGeneration,
          row.meetingTranscriptGeneration == generation
        else { throw DevControlMeetingFixture.InputError.storage }
        let receipt = MeetingTranscriptReplacement(
          meetingID: meetingID, previous: nil, previousRow: nil,
          candidate: .init(
            generation: generation, echoTurnIDs: ready.echoTurnIDs,
            speakerOutcomes: ready.speakerOutcomes),
          candidateRow: row, candidateTimingSidecar: timing)
        try await writer.run { store in
          try staging.save(ready)
          try staging.saveTranscriptReplacement(receipt)
          try store.publishFixtureFolder(meetingID: meetingID)
        }
        unpublishedReceipts[meetingID] = receipt
        unresolvedReceipts.insert(meetingID)
        persistence.adopt(ready)
        publish()
        guard let published = await publishCommitted(receipt, inMemoryCandidateTiming: timing)
        else {
          throw DevControlMeetingFixture.InputError.storage
        }
        if let lookups, !hasUnresolvedTranscriptReceipt(meetingID), isStillOwned(meetingID) {
          await deps.correctTranscript(
            published, lookups,
            { [weak self] in
              guard let self else { return false }
              return self.isStillOwned(meetingID)
                && self.records[meetingID]?.committedTranscriptGeneration == generation
            },
            { _ in })
        }
        guard isStillOwned(meetingID) else { throw CancellationError() }
        try? await writer.run { _ in try lease.remove() }
        return ready
      } catch {
        try? await writer.run { _ in try lease.remove() }
        throw error
      }
    }
  #endif

  // MARK: - User actions on a meeting

  /// Whether Transcribe again may run for this meeting now (#4008): the one answer the detail
  /// view and dev control show. Reads only observable state, so the button follows it. A
  /// `.processing` meeting no pass owns (its end could not be saved) is offered: no running
  /// pass, no deletion, no launch recovery still to run. A queued meeting is offered when no
  /// queue will take it: the disk was full (the queue starts again and checks the disk again),
  /// or the queue ended without it (its pass's first save failed).
  func canTranscribeAgain(_ meetingID: UUID) -> Bool {
    guard launchTask == nil, !quitting, let record = live[meetingID],
      record.isWritableByThisBuild, record.audioKept, !record.deletionRequested,
      !isActive(meetingID), !closeOwned.contains(meetingID),
      // #3973 C2: an unsettled commit receipt is settled by the next launch first.
      // Retry when timing-only failure is the only reason the commit receipt stayed pending (#5044).
      !hasUnresolvedTranscriptReceipt(meetingID)
    else { return false }
    if record.state == .queued { return queueWaitsForSpace || queueTask == nil }
    return [.failed, .ready, .interrupted, .processing].contains(record.state)
  }

  /// Transcribe again with `engine` (#3973 C2): a new attempt, frozen now from the current
  /// meeting language against that engine, so a new Start value never reaches a saved
  /// attempt and an old one never reaches this. The transcript shown so far stays until the new
  /// one commits. A meeting left queued or processing with no pass (its attempt never ran to
  /// an end) continues its saved attempt instead (`resumeAttempt`). True when the meeting was
  /// queued (or, waiting for space, the queue was started again); false when it was refused or
  /// its queued state could not be saved.
  @discardableResult
  func transcribeAgain(meetingID: UUID, engine: MeetingEngineChoice) async -> Bool {
    let wordLookups = deps.liveVocabulary().lookups
    // Launch recovery decides first what an unfinished meeting is (it requeues them itself).
    if let launchTask { await launchTask.value }
    guard canTranscribeAgain(meetingID), let record = live[meetingID] else { return false }
    if [.queued, .processing].contains(record.state) {
      return await resumeAttempt(meetingID: meetingID)
    }
    return await queue(
      meetingID,
      attempt: MeetingAttemptConfiguration(
        requestedEngine: engine, language: deps.meetingLanguage(),
        supports: deps.engineSupportsLanguage),
      startsNewAttempt: true, wordLookups: wordLookups)
  }

  /// #3973 C3: the engines Transcribe again offers: the ready ones, the Transcript engine
  /// setting's first.
  var transcribeAgainEngines: [MeetingEngineChoice] {
    let preferred = deps.meetingTranscriptEngine()
    return ([preferred] + MeetingEngineChoice.allCases.filter { $0 != preferred })
      .filter { deps.isEngineReady($0) }
  }

  /// Continues the meeting's saved attempt (#3973 C2): its engine and language as saved, never
  /// Settings. For a meeting left queued or processing with no pass running.
  @discardableResult
  func resumeAttempt(meetingID: UUID) async -> Bool {
    if let launchTask { await launchTask.value }
    guard canTranscribeAgain(meetingID), let record = live[meetingID] else { return false }
    return await queue(
      meetingID, attempt: record.pendingAttempt ?? record.attemptFromStartValues(),
      startsNewAttempt: false)
  }

  /// Queues `attempt` for the meeting and starts the queue.
  private func queue(
    _ meetingID: UUID, attempt: MeetingAttemptConfiguration, startsNewAttempt: Bool,
    wordLookups: WordCorrector.Lookups? = nil
  ) async -> Bool {
    guard canTranscribeAgain(meetingID) else { return false }
    if startsNewAttempt, timingOnlyPendingReceipts[meetingID] != nil {
      // Settle the previous generation's timing if space is now available; if settling still
      // fails, keep `transcript-replacement.json` intact until the replacement commits.
      await retryPendingTimingSettlements(only: meetingID)
    }
    // Re-read the live record after awaiting any timing retry so concurrent rename or Delete Audio
    // edits are never overwritten.
    guard canTranscribeAgain(meetingID), var record = live[meetingID] else { return false }
    // #3147 PR4B: a new attempt over this audio withdraws any compaction before it suspends.
    withdrawAudioCompaction(meetingID)
    if record.state == .queued, record.pendingAttempt == attempt {
      // Left queued (a full disk, or a pass whose first save failed): nothing to save, the
      // queue starts again and checks the disk again.
      startQueueIfNeeded(resetRefusals: true)
      return true
    }
    // A legacy continuation can synthesize an ID without being a new user attempt.
    if startsNewAttempt { record.didUseAutomaticFinalPassRetry = nil }
    let previousSnapshot = wordSnapshots[meetingID]
    let continuesAttempt = record.pendingAttempt?.attemptID == attempt.attemptID
    if !continuesAttempt {
      wordSnapshots[meetingID] = wordLookups.map { (attempt.attemptID, $0) }
    }
    record.beginAttempt(attempt)
    record.state = .queued
    guard await persist(record) else {
      if !continuesAttempt,
        live[meetingID]?.pendingAttempt?.attemptID == previousSnapshot?.attemptID
      {
        wordSnapshots[meetingID] = previousSnapshot
      }
      return false
    }
    // Read again after the save: a Delete audio, a deletion or a quit meanwhile wins.
    guard let current = live[meetingID], current.pendingAttempt?.attemptID == attempt.attemptID,
      current.state == .queued, current.audioKept,
      current.isWritableByThisBuild, isStillOwned(meetingID), !removingAudio.contains(meetingID),
      !closeOwned.contains(meetingID)
    else { return false }
    // A new attempt over the same audio: the recording's facts carry over when known.
    openAttempts[meetingID] =
      openAttempts[meetingID] ?? lastAttemptFacts[meetingID]?.reopened ?? AttemptFacts()
    if queueTask != nil { retriedDuringDrain.insert(meetingID) }
    startQueueIfNeeded(resetRefusals: true)
    return true
  }

  /// #3147 PR4: true only when the new title was saved. A refused rename (unknown commit, a
  /// meeting that is gone) or a failed write is false, so the inline title can keep the edit and
  /// offer to try again instead of showing a name that was never stored.
  @discardableResult
  func rename(meetingID: UUID, title: String) async -> Bool {
    await waitForCommitSettlement(meetingID)
    guard !unknownCommits.contains(meetingID), var record = live[meetingID] else { return false }
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    record.title = trimmed.isEmpty ? nil : String(trimmed.prefix(120))
    return await persist(record)
  }

  /// #4012 D8, R6: a summary's AI title names a meeting that has no name yet. Read from the
  /// latest record just before the save, so a rename, the calendar's name or a deletion
  /// meanwhile wins; it never names a meeting the user already named.
  func assignAITitle(meetingID: UUID, title: String) async {
    // `MeetingSummary.splitHeader` keeps titles to one short line.
    await fillEmptyTitle(meetingID: meetingID, title: title)
  }

  /// Names a meeting that has no name yet: the summary's AI title, or a calling site's caller
  /// (#5466). Read from the latest record just before the save, so a rename, the calendar's name,
  /// an earlier fill or a deletion meanwhile wins.
  private func fillEmptyTitle(meetingID: UUID, title: String) async {
    await waitForCommitSettlement(meetingID)
    guard !unknownCommits.contains(meetingID), var record = live[meetingID], record.title == nil,
      !deleting.contains(meetingID),
      !closeOwned.contains(meetingID)
    else { return }
    record.title = String(title.prefix(120))
    await persist(record)
  }

  /// #5466: one qualifying capture of a calling site's in-call panel while `meetingID` records:
  /// complete, about one page of the site, bound to the call holding the microphone. A new
  /// party is saved as a fact at once; the first one names a meeting that has no name yet.
  private func callerPanelRead(_ panel: CallingSitePanel?, meetingID: UUID) {
    guard case .recording(let current, _) = phase, current == meetingID else { return }
    var reads = callerReads[meetingID] ?? CallerReads()
    reads.qualified = true
    var added: [CallPartyFact] = []
    for party in panel?.parties ?? [] {
      guard let fact = CallPartyFact(name: party.name, number: party.number),
        !reads.parties.contains(fact), !added.contains(fact),
        reads.parties.count + added.count < Self.maximumCallParties
      else { continue }
      added.append(fact)
    }
    let first = reads.parties.isEmpty ? added.first : nil
    reads.parties += added
    callerReads[meetingID] = reads
    guard !added.isEmpty else { return }
    // Counts only: a name or number never reaches the log.
    deps.log(
      "meeting caller read name=\(added.contains { $0.name != nil } ? 1 : 0) "
        + "number=\(added.contains { $0.number != nil } ? 1 : 0) count=\(reads.parties.count)")
    let capturedAt = Date()
    let facts = added.map {
      $0.fact(source: MeetingFact.googleVoicePageSource, capturedAt: capturedAt)
    }
    Task { [documents] in await documents.recordFacts(meetingID, facts) }
    if let first {
      let title = String(
        localized: "Call with \(first.label)",
        comment: "History, a meeting: the name given to a phone call recording, with the other party's name or number.")
      Task { [weak self] in await self?.fillEmptyTitle(meetingID: meetingID, title: title) }
    }
  }

  /// True only when the deletion mark was saved AND every audio file was removed; a refused
  /// request, a failed save or a failed removal (the mark stays and the next launch retries)
  /// is false.
  @discardableResult
  func deleteAudio(meetingID: UUID) async -> Bool {
    await deleteAudio(meetingID: meetingID, hold: nil, ownsAudioRemovalClaim: false)
  }

  private func deleteAudio(
    meetingID: UUID,
    hold existingHold: PlaybackArbiter.DeletionHoldToken?,
    ownsAudioRemovalClaim: Bool
  ) async -> Bool {
    if !ownsAudioRemovalClaim, let active = inFlightAudioDeletions[meetingID] {
      existingHold?.release()
      return await active.value
    }
    // #3973 C2: an unknown commit outcome blocks every record edit until the next launch.
    guard !unknownCommits.contains(meetingID), live[meetingID] != nil,
      !isActive(meetingID, ignoringAudioRemovalClaim: ownsAudioRemovalClaim),
      !closeOwned.contains(meetingID)
    else {
      existingHold?.release()
      if ownsAudioRemovalClaim {
        removingAudio.remove(meetingID)
        workChanged()
      }
      return false
    }
    // Claimed in the same turn as the guard (#3994): a pass cannot start on this audio while
    // silence settles and its removal is saved and carried out.
    if !ownsAudioRemovalClaim {
      removingAudio.insert(meetingID)
      // #3147 PR4B: publication authority is withdrawn in the same turn as the claim.
      withdrawAudioCompaction(meetingID)
      workChanged()
    }
    let task = Task<Bool, Never> { @MainActor in
      var hold = existingHold
      defer { hold?.release() }
      if hold == nil, let playbackArbiter {
        guard let acquired = await playbackArbiter.beginSilencePreflight(for: .meeting(meetingID))
        else { return false }
        hold = acquired
      }
      guard !unknownCommits.contains(meetingID), var record = live[meetingID],
        !isActive(meetingID, ignoringAudioRemovalClaim: true),
        !closeOwned.contains(meetingID)
      else { return false }
      // The decision is durable before any file goes: `audioKept == false` is the marker, so an
      // exit or a failed removal part-way never leaves a record that still offers the audio, and
      // the next launch finishes the removal (`finishAudioDeletion`).
      record.audioKept = false
      if record.state == .queued || record.state == .interrupted {
        record.state = .failed
        record.failureCode = "audio_deleted"
      }
      guard await persist(record) else { return false }
      wordSnapshots.removeValue(forKey: meetingID)
      return await finishAudioDeletion(meetingID)
    }
    inFlightAudioDeletions[meetingID] = task
    defer {
      inFlightAudioDeletions.removeValue(forKey: meetingID)
      removingAudio.remove(meetingID)
      workChanged()
      queueMayHaveWork(meetingID)
    }
    return await task.value
  }

  // MARK: - Recording retention (#3147)

  /// A finished meeting whose audio is still kept, and when it ended.
  struct AudioRetentionCandidate: Sendable, Equatable {
    let meetingID: UUID
    let endedAt: Date
  }

  /// What became of Settings' Delete all meeting audio.
  struct BulkAudioDeletion: Sendable, Equatable {
    var removed = 0
    /// Meetings recording, processing or otherwise owned by work right now; their audio stays.
    var skipped = 0
    /// The mark could not be saved or a file could not be removed.
    var failed = 0
  }

  /// Settings' "Delete all meeting audio": every saved meeting's audio through Delete audio,
  /// once launch has loaded every record. The meetings, their notes, summaries and History rows
  /// stay. Each meeting is checked when its turn comes: one recording, stopping, processing or
  /// owned by a close or an unknown save is skipped; queued, failed, interrupted and playing
  /// meetings are explicit-delete targets (playback stops first, as for Delete audio). A meeting
  /// whose earlier removal failed part-way (marked as deleted, files still there) is retried
  /// here too, so a second click finishes what the first could not.
  func deleteAllAudio() async -> BulkAudioDeletion {
    if let launchTask { await launchTask.value }
    var result = BulkAudioDeletion()
    let ids = live.values.filter { needsAudioDeletion($0) }.map(\.id)
    for meetingID in ids {
      guard let record = live[meetingID], needsAudioDeletion(record) else { continue }
      guard !isActive(meetingID), !closeOwned.contains(meetingID),
        !unknownCommits.contains(meetingID), record.state != .recording, record.state != .stopping
      else {
        result.skipped += 1
        continue
      }
      if await deleteAudio(meetingID: meetingID) {
        result.removed += 1
      } else {
        result.failed += 1
      }
    }
    return result
  }

  /// History's Delete recordings only for one meeting (#3147 PR2), with Delete all meeting
  /// audio's per-meeting rule: a meeting recording, stopping or owned by other work is skipped;
  /// one with no audio left is already absent; an unknown meeting is skipped (no record to edit).
  func deleteAudioForHistory(meetingID: UUID) async -> HistoryDeleteOutcome {
    if let launchTask { await launchTask.value }
    guard let record = live[meetingID] else { return .skipped }
    guard needsAudioDeletion(record) else { return .alreadyAbsent }
    guard !isActive(meetingID), !closeOwned.contains(meetingID),
      !unknownCommits.contains(meetingID), record.state != .recording, record.state != .stopping
    else { return .skipped }
    return await deleteAudio(meetingID: meetingID) ? .removed : .failed
  }

  /// Audio still kept, or marked as deleted with files left behind by a failed removal.
  private func needsAudioDeletion(_ record: MeetingRecord) -> Bool {
    guard !record.deletionRequested else { return false }
    if record.audioKept { return true }
    return (try? deps.store.segmentFiles(meeting: record.id))?.isEmpty == false
  }

  /// What became of one retention removal.
  enum AudioRetentionOutcome: Sendable, Equatable {
    case removed
    /// No longer eligible when its turn came.
    case skipped
    /// The mark could not be saved or a file could not be removed (the mark stays; the next
    /// launch retries the files).
    case failed
  }

  /// Saved meetings whose audio is still kept and that no work owns now, once launch has loaded
  /// every record: ready, failed and interrupted meetings (a failed transcription does not exempt
  /// its audio). Recording, stopping, queued and processing meetings, deleting ones and those a
  /// close or an unknown save still owns are left out. Folders this run could not read, or a
  /// newer build wrote, are not records here, so retention never touches them.
  func audioRetentionCandidates() async -> [AudioRetentionCandidate] {
    if let launchTask { await launchTask.value }
    return live.values.compactMap { record in
      guard isRetentionEligible(record), let endedAt = record.endedAt else { return nil }
      return AudioRetentionCandidate(meetingID: record.id, endedAt: endedAt)
    }
  }

  /// Retention's audio-only removal: rechecks the meeting now (still finished and kept, not
  /// active, not playing) and asks `stillEligible` with its end date under the current policy,
  /// then takes the same path as Delete audio. Removed only when the files are actually gone.
  /// Every check runs in the same main-actor turn as Delete audio's own guard and claim, so
  /// nothing can start between them.
  func removeAudioForRetention(
    meetingID: UUID, stillEligible: @MainActor (Date) -> Bool
  ) async -> AudioRetentionOutcome {
    guard let record = live[meetingID], isRetentionEligible(record),
      let endedAt = record.endedAt, stillEligible(endedAt),
      playbackArbiter?.isPlaying(.meeting(meetingID)) != true, !isExportingAudio(meetingID)
    else { return .skipped }
    guard let playbackArbiter else {
      return await deleteAudio(meetingID: meetingID) ? .removed : .failed
    }
    removingAudio.insert(meetingID)
    withdrawAudioCompaction(meetingID)
    workChanged()
    guard let hold = await playbackArbiter.beginSilencePreflight(for: .meeting(meetingID)) else {
      removingAudio.remove(meetingID)
      workChanged()
      return .failed
    }
    guard let refreshed = live[meetingID],
      isRetentionEligible(refreshed, ignoringAudioRemovalClaim: true),
      let refreshedEndedAt = refreshed.endedAt, stillEligible(refreshedEndedAt),
      !isExportingAudio(meetingID)
    else {
      hold.release()
      removingAudio.remove(meetingID)
      workChanged()
      return .skipped
    }
    return await deleteAudio(
      meetingID: meetingID, hold: hold, ownsAudioRemovalClaim: true) ? .removed : .failed
  }

  private func isRetentionEligible(
    _ record: MeetingRecord, ignoringAudioRemovalClaim: Bool = false
  ) -> Bool {
    let saved: Bool
    switch record.state {
    case .ready, .failed, .interrupted: saved = true
    case .recording, .stopping, .queued, .processing, .notesOnly: saved = false
    }
    return saved && record.audioKept && !record.deletionRequested
      && !isActive(record.id, ignoringAudioRemovalClaim: ignoringAudioRemovalClaim)
      && !closeOwned.contains(record.id)
      && !unknownCommits.contains(record.id)
  }

  /// Removes the audio of a meeting whose record says it is deleted. Repeatable: a launch runs
  /// it for every such meeting, and with no files left it does nothing.
  /// True when every file went.
  @discardableResult
  private func finishAudioDeletion(_ meetingID: UUID) async -> Bool {
    // #3147 PR4B: a compaction of this meeting has ended (its own outputs removed) first.
    await settleAudioCompaction(meetingID)
    playbackArbiter?.stopForDeletion(.meeting(meetingID))
    do {
      try await writer.run { store in
        try store.deleteAudio(meeting: meetingID)
        try MeetingProcessingCheckpointStore(meetingFolder: store.folder(for: meetingID)).clear()
      }
      return true
    } catch {
      deps.log("meeting delete audio failed error=\(type(of: error))")
      notice = .storageFailed
      return false
    }
  }

  /// The one deletion authority (R12, R19): History's delete of a meeting row comes here too.
  /// False when the deletion could not be done now (#4079): the mark could not be saved, the
  /// row or the folder could not be removed, or an orphan row's folder is still there. History
  /// then says so. A deletion already running, or one deferred to the next launch behind a
  /// close that still owns the files, is not a failure.
  @discardableResult
  func delete(meetingID: UUID) async -> Bool {
    await delete(meetingID: meetingID, hold: nil)
  }

  private func delete(
    meetingID: UUID, hold existingHold: PlaybackArbiter.DeletionHoldToken?
  ) async -> Bool {
    // History can ask before the launch listing finished; the meeting is known after it.
    if live[meetingID] == nil, let launchTask { await launchTask.value }
    if let active = inFlightPreCommitDeletions[meetingID] {
      existingHold?.release()
      return await active.value
    }
    guard !deleting.contains(meetingID) else {
      existingHold?.release()
      return true
    }
    guard live[meetingID] != nil else {
      existingHold?.release()
      return await deleteOrphan(meetingID: meetingID)
    }
    if existingHold == nil {
      let task = Task<Bool, Never> { @MainActor in
        defer { inFlightPreCommitDeletions.removeValue(forKey: meetingID) }
        var hold: PlaybackArbiter.DeletionHoldToken?
        if let playbackArbiter {
          guard
            let acquired = await playbackArbiter.beginSilencePreflight(for: .meeting(meetingID))
          else { return false }
          hold = acquired
        }
        defer { hold?.release() }
        return await self.performMarkedDeletion(meetingID: meetingID) {
          inFlightPreCommitDeletions.removeValue(forKey: meetingID)
        }
      }
      inFlightPreCommitDeletions[meetingID] = task
      return await task.value
    }
    defer { existingHold?.release() }
    return await performMarkedDeletion(meetingID: meetingID, onMarkDurable: {})
  }

  private func performMarkedDeletion(
    meetingID: UUID, onMarkDurable: @MainActor () -> Void
  ) async -> Bool {
    guard !deleting.contains(meetingID), var record = live[meetingID] else { return true }
    deleting.insert(meetingID)
    // #3147 PR4B: publication authority is withdrawn before the first suspension.
    withdrawAudioCompaction(meetingID)
    workChanged()
    defer {
      deleting.remove(meetingID)
      workChanged()
      queueMayHaveWork(meetingID)
    }
    // #3973: live words go now, before any write: admission closes and the lines clear. Their
    // cleanup never holds up the deletion.
    deps.liveWords?.delete(meetingID: meetingID)
    record.deletionRequested = true
    guard await persist(record) else { return false }
    onMarkDurable()
    // #4013: once the deletion is marked, the recording's speaker capture adds and saves
    // nothing more (the store also refuses). A mark that failed leaves it running, since the
    // recording goes on.
    takeSpeakerSession(meetingID)?.cancel()
    unsavedSpeakerSessions.removeValue(forKey: meetingID)?.cancel()
    endMuteFollow(meetingID)
    // The notes this session knows, read before they are forgotten (R54 `has_notes`).
    let hadNotes = !documents.notes(meetingID).isEmpty
    // Marked: no draft may be written any more (the store also refuses).
    documents.forget(meetingID)
    // Logical summary attempt and document work end before the folder is removed (#5027).
    await summaries?.cancelAndWait(meetingID)
    // #5652: no note is written for it any more; one that was sent stays in the other app.
    await noteSender?.cancelAndWait(meetingID)
    switch phase {
    case .recording(let id, _) where id == meetingID: await stop(reason: .user)
    case .starting where activeMeetingID == meetingID: await stop(reason: .user)
    case .stopping(let id) where id == meetingID:
      // Its files are still closing: wait for the Stop to finish before removing them.
      await MeetingWorkAdmission.waitUntil { [weak self] in
        self?.phase != .stopping(meetingID: meetingID)
      }
    default: break
    }
    // Ends an attempt still open (recording, queued, processing); a finished one already
    // sent its row.
    endAttempt(record, outcome: .deletedBeforeReady, hasNotes: hadNotes)
    return await finishDeletion(record)
  }

  func playbackPreflightForDeleteAll() async -> (
    token: PlaybackArbiter.AllMeetingsHoldToken, unsilenced: Set<UUID>
  )? {
    guard let playbackArbiter else { return nil }
    return await playbackArbiter.beginAllMeetingsSilencePreflight()
  }

  func hasSilencingMeeting() -> Bool {
    playbackArbiter?.silencingMeetingIDs().isEmpty == false
  }

  /// History's Delete All (R19): marks every listed meeting for deletion DURABLY before
  /// returning (History empties its own store right after), then finishes each deletion.
  /// Each mark waits behind queued writes, all within one second shared by every meeting; the
  /// wait suspends, so the main actor keeps running (#4102). History's queue stays held across
  /// it, so later History commands wait. Returns false when any meeting could not be marked in
  /// time; History then refuses its bulk handoff, though meetings already marked are still
  /// deleted one by one, rows included.
  func deleteForHistoryDeleteAll(meetingIDs: [UUID]) async -> Bool {
    let deadline = DispatchTime.now() + 1
    var marked: [(UUID, PlaybackArbiter.DeletionHoldToken?)] = []
    var allMarked = true
    for meetingID in meetingIDs {
      // The live copy now, not one read before another meeting's mark suspended (#4102).
      guard var record = live[meetingID] else {
        // No folder means nothing to delete; a folder this session could not read cannot be
        // marked.
        if FileManager.default.fileExists(atPath: deps.store.folder(for: meetingID).path) {
          allMarked = false
        }
        continue
      }
      record.deletionRequested = true
      withdrawAudioCompaction(meetingID)
      #if DEBUG
        deleteAllMarkDeadlinesForTesting.append(deadline)
      #endif
      let token = playbackArbiter?.beginDeletionHold(.meeting(meetingID))
      switch await persistWithinStatus(
        record, until: deadline,
        lateOutcome: { [weak self] saved in
          // Marked after all: finish its deletion (History refused its bulk handoff this time).
          guard let self, saved else {
            token?.release()
            return
          }
          Task { await self.delete(meetingID: meetingID, hold: token) }
        })
      {
      case .saved:
        marked.append((meetingID, token))
      case .inFlight:
        allMarked = false
      case .failed:
        token?.release()
        allMarked = false
      }
    }
    // Marked meetings are deleted either way, each on its own task: its row removal joins
    // History's queue, which this Delete All still holds, so it is never awaited here.
    for (meetingID, token) in marked {
      Task { await delete(meetingID: meetingID, hold: token) }
    }
    return allMarked
  }

  /// Cancels the meeting's pass, awaits its end (so no checkpoint save is in flight), then
  /// removes the History row and the folder.
  /// A History row whose meeting has no record (its folder is gone): the row is removed only
  /// when the folder is confirmed absent. A folder that is still there but unreadable, or one a
  /// newer EnviousWispr saved, is never touched; false says the row stays (whole-diff review r1
  /// F2).
  @discardableResult
  func deleteOrphan(meetingID: UUID) async -> Bool {
    if live[meetingID] == nil, let launchTask { await launchTask.value }
    guard live[meetingID] == nil, !newerFormatMeetings.contains(where: { $0.id == meetingID })
    else { return false }
    // Only a confirmed absence (lstat says ENOENT) removes the row; a folder that is there, or
    // a path whose state cannot be read (permission, I/O), is refused (whole-diff review r2 F2).
    let absent: Bool
    do {
      absent = try await writer.run { store in Self.confirmedAbsent(store.folder(for: meetingID)) }
    } catch {
      absent = false
    }
    guard absent else {
      deps.log("meeting orphan delete refused reason=folder_present_or_unreadable")
      return false
    }
    // #4075 S1: the folder check suspended, so the meeting is checked again before any row
    // goes, and the rows to remove are taken once: this removes that set, not rows arriving
    // later.
    guard live[meetingID] == nil, !newerFormatMeetings.contains(where: { $0.id == meetingID })
    else { return false }
    do {
      let targets = try await deps.meetingRowIDs(meetingID)
      guard live[meetingID] == nil, !newerFormatMeetings.contains(where: { $0.id == meetingID })
      else { return false }
      for rowID in targets { try await deps.removeTranscriptRow(rowID) }
    } catch {
      deps.log("meeting orphan delete failed error=\(type(of: error))")
      return false
    }
    return true
  }

  /// True only when the path is confirmed not to exist; any other answer, or an error reading
  /// it, is false.
  nonisolated static func confirmedAbsent(_ url: URL) -> Bool {
    var info = stat()
    if lstat(url.path, &info) == 0 { return false }
    return errno == ENOENT
  }

  /// False when the row or the folder could not be removed now (#4079).
  @discardableResult
  private func finishDeletion(_ record: MeetingRecord) async -> Bool {
    if processing?.meetingID == record.id { job?.cancel() }
    await waitUntilNotProcessing(record.id)
    // #3147 PR4B: a compaction of this meeting has ended before its folder goes.
    await settleAudioCompaction(record.id)
    guard !closeOwned.contains(record.id) else {
      // A timed-out close still owns its files: the mark stays and the next launch deletes.
      deps.log("meeting delete deferred reason=close_owned")
      return true
    }
    do {
      // #4075 S1: awaited. `delete(meetingID:)` keeps its deleting claim, and the durable
      // deletion mark and live record stay, until the folder is gone too.
      try await deps.removeTranscriptRow(record.transcriptID)
      let meetingID = record.id
      playbackArbiter?.stopForDeletion(.meeting(meetingID))
      try await writer.run { try $0.deleteFolder(meeting: meetingID) }
      discardSegmentSaves(record.id)
      // #3973 C2: the receipt went with the folder.
      unpublishedReceipts.removeValue(forKey: record.id)
      unresolvedReceipts.remove(record.id)
      timingOnlyPendingReceipts.removeValue(forKey: record.id)
      unknownCommits.remove(record.id)
      persistence.remove(record.id)
      publish()
      return true
    } catch {
      // The marker stays in the folder; the next launch finishes the deletion.
      deps.log("meeting delete incomplete error=\(type(of: error))")
      return false
    }
  }

  /// Ends a pass claim that never began its work: waiters resume, admission is offered again.
  private func releaseProcessingClaim() {
    processing = nil
    let waiters = processEndWaiters
    processEndWaiters.removeAll()
    for waiter in waiters { waiter.resume() }
    workChanged()
  }

  private func waitUntilNotProcessing(_ meetingID: UUID) async {
    while processing?.meetingID == meetingID {
      await withCheckedContinuation { processEndWaiters.append($0) }
    }
  }

  func isActive(_ meetingID: UUID) -> Bool {
    isActive(meetingID, ignoringAudioRemovalClaim: false)
  }

  private func isActive(_ meetingID: UUID, ignoringAudioRemovalClaim: Bool) -> Bool {
    if processing?.meetingID == meetingID || deleting.contains(meetingID)
      || (!ignoringAudioRemovalClaim && removingAudio.contains(meetingID))
    {
      return true
    }
    switch phase {
    case .recording(let id, _), .stopping(let id): return id == meetingID
    case .starting: return activeMeetingID == meetingID
    case .idle: return false
    }
  }

  /// #3147 PR4B: a closed code for a compacted-audio finding, for the log (never a file name or
  /// any meeting content).
  nonisolated static func logCode(_ finding: MeetingTrackRecovery.CompressedProblem) -> String {
    switch finding {
    case .selectionRefused: return "selection_refused"
    case .compressedUnusable: return "compacted_unusable"
    case .fellBackToOriginals: return "fell_back_to_originals"
    case .originalsUnavailable: return "originals_unavailable"
    case .uncoveredOriginal: return "uncovered_original"
    }
  }

  // MARK: - Audio compaction (#3147 PR4B)

  /// What one `compactAudio` run did, for the scheduler.
  enum CompactionAttempt: Equatable, Sendable {
    /// The verified copy is the meeting's audio authority now.
    case committed
    /// The meeting was playing when the copy was ready: nothing published; try again later.
    case deferred
    /// The copy would save no bytes; the decline is saved on the meeting (#4989), so it is not
    /// tried again until its transcript or segment lists change.
    case noSavings
    /// The meeting changed, was claimed by other work or could not be claimed: nothing done.
    case stale
    /// A Save audio of the meeting was running: nothing published; the export's end (observed)
    /// makes the meeting a candidate again, so it is not parked.
    case blocked
    /// Preparation or publication failed; the previous representation stays the authority.
    case failed
  }

  /// A meeting compaction may claim now: a ready meeting this build can write, keeping its audio,
  /// not compacted, owned by no other work (recording, a pass, a deletion, Delete audio, a close,
  /// an unsettled commit) and with no record write still on its way.
  /// `forDecline` is for saving a no-savings decline (#4989): it also admits a running Save audio
  /// (the decline changes the record, never a file the export reads). A record write still on its
  /// way still refuses: the decline is built on the live copy, so saving it then could make a
  /// change that is about to fail (a rename) durable after all.
  private func isCompactionEligible(_ meetingID: UUID, forDecline: Bool = false) -> Bool {
    guard launched, launchTask == nil, !quitting, let record = live[meetingID],
      record.isWritableByThisBuild, record.state == .ready, record.audioKept,
      !record.deletionRequested, record.compressedAudio == nil, committedAudio[meetingID] == nil,
      !record.isCompactionDeclinedForCurrentAudio,
      !isActive(meetingID), !closeOwned.contains(meetingID), !unknownCommits.contains(meetingID),
      !hasUnresolvedTranscriptReceipt(meetingID), unpublishedReceipts[meetingID] == nil,
      !persistence.hasUnansweredWrites(meetingID), forDecline || !isExportingAudio(meetingID)
    else { return false }
    return true
  }

  /// Meetings the scheduler may compact now, newest first.
  func audioCompactionCandidates() -> [UUID] {
    meetings.map(\.id).filter {
      isCompactionEligible($0) && compactionClaims[$0] == nil && compactionWork[$0] == nil
    }
  }

  /// Meetings holding a committed compacted copy, whose superseded originals the scheduler may
  /// remove (it asks `retireSupersededAudio`, which re-checks everything).
  func audioRetirementCandidates() -> [UUID] {
    guard launched, launchTask == nil, !quitting else { return [] }
    // Not while a page holds a player of the meeting (retirement would end it for good) or a
    // Save audio of it is running (it reads the files now); the export's end is observed.
    return meetings.map(\.id).filter {
      committedAudio[$0] != nil && playbackArbiter?.hasPlayer(.meeting($0)) != true
        && !isExportingAudio($0)
    }
  }

  /// Claims one meeting for compaction, against its record now (generation and segments). Nil
  /// when it is not eligible or already claimed. Synchronous: nothing can start in between.
  func claimAudioCompaction(meetingID: UUID) -> MeetingAudioCompactionTicket? {
    guard isCompactionEligible(meetingID), compactionClaims[meetingID] == nil,
      let record = live[meetingID]
    else { return nil }
    let ticket = MeetingAudioCompactionTicket(
      meetingID: meetingID, claimID: UUID(),
      transcriptGeneration: record.committedTranscriptGeneration,
      sourceSegments: record.segments)
    compactionClaims[meetingID] = ticket.claimID
    return ticket
  }

  /// Releases `ticket`'s claim (a preparation that failed or will not be published). A claim
  /// withdrawn or replaced meanwhile is left alone.
  func abandonAudioCompaction(_ ticket: MeetingAudioCompactionTicket) {
    if compactionClaims[ticket.meetingID] == ticket.claimID {
      compactionClaims[ticket.meetingID] = nil
    }
  }

  /// Publishes a verified compacted copy as the meeting's audio authority, or refuses.
  ///
  /// Every check runs in one main-actor turn after the preparation's last suspension: the claim
  /// is still this ticket's; the meeting is still eligible with the claimed generation and
  /// segments; no player of it is open (else `.skipped`, deferred). Then no player is offered while
  /// the store commits on the writer (`MeetingStore.commitCompressedAudio`, which rechecks
  /// generation and segments against the record on disk, verifies every byte and never deletes
  /// an original); only after a successful commit do the old players stop and the source change.
  /// A refused or failed publication removes the copy's uncommitted files and changes no player.
  func finishAudioCompaction(
    _ ticket: MeetingAudioCompactionTicket, verified: VerifiedMeetingAudioInventory
  ) async -> MeetingAudioCompactionOutcome {
    let meetingID = ticket.meetingID
    let folder = deps.store.folder(for: meetingID)
    if compactionClaims[meetingID] == ticket.claimID, isExportingAudio(meetingID) {
      // Decided in the same turn as the refusal, so an export that ends right after still
      // finds the meeting retried (the scheduler is not told "stale" and does not park it).
      abandonAudioCompaction(ticket)
      MeetingAudioCompactor.discard(verified, folder: folder)
      deps.log("meeting compaction deferred reason=export_running")
      return .blocked
    }
    guard compactionClaims[meetingID] == ticket.claimID, isCompactionEligible(meetingID),
      let record = live[meetingID],
      record.committedTranscriptGeneration == ticket.transcriptGeneration,
      record.segments == ticket.sourceSegments,
      verified.inventory.transcriptGeneration == ticket.transcriptGeneration
    else {
      abandonAudioCompaction(ticket)
      MeetingAudioCompactor.discard(verified, folder: folder)
      return .stale
    }
    if playbackArbiter?.hasPlayer(.meeting(meetingID)) == true {
      // Never under an open player, playing or paused: switching the source would rebuild it
      // and lose its place. The copy goes and a later pass tries again.
      abandonAudioCompaction(ticket)
      MeetingAudioCompactor.discard(verified, folder: folder)
      deps.log("meeting compaction deferred reason=player_open")
      return .skipped
    }
    // From here until the commit is answered no player is offered, so none can start on the
    // old files and then be replaced (a paused one is dropped and rebuilt afterwards).
    publishingCompaction.insert(meetingID)
    playbackArbiter?.holdStarts(.meeting(meetingID))
    defer {
      publishingCompaction.remove(meetingID)
      playbackArbiter?.releaseStarts(.meeting(meetingID))
    }
    let inventory = verified.inventory
    let generation = ticket.transcriptGeneration
    let segments = ticket.sourceSegments
    do {
      _ = try await writer.run { store in
        try store.commitCompressedAudio(
          meeting: meetingID, expectedTranscriptGeneration: generation,
          expectedSegments: segments, inventory: inventory)
      }
    } catch {
      abandonAudioCompaction(ticket)
      MeetingAudioCompactor.discard(verified, folder: folder)
      deps.log("meeting compaction not published error=\(Self.compactionLogCode(error))")
      return Self.isStaleCompaction(error) ? .stale : .failed
    }
    // Durable now. Players of the old files are obsolete (the source changes with the
    // representation; the originals are still there, so nothing broke meanwhile), then every
    // copy of the record carries the inventory, whatever else happened meanwhile.
    playbackArbiter?.stopForDeletion(.meeting(meetingID))
    adoptCommittedAudio(inventory, for: meetingID)
    abandonAudioCompaction(ticket)
    return .committed
  }

  /// Claims, prepares and publishes one meeting's compacted audio with `compactor`. Registered
  /// while it runs, so a deletion can cancel it and wait for its end.
  func compactAudio(meetingID: UUID, with compactor: any MeetingAudioCompacting) async
    -> CompactionAttempt
  {
    if isExportingAudio(meetingID) { return .blocked }
    guard compactionWork[meetingID] == nil, let ticket = claimAudioCompaction(meetingID: meetingID),
      let record = live[meetingID]
    else { return .stale }
    let folder = deps.store.folder(for: meetingID)
    let work = Task { [weak self] () -> CompactionAttempt in
      do {
        let verified = try await compactor.prepare(ticket: ticket, record: record, folder: folder)
        guard let self else {
          MeetingAudioCompactor.discard(verified, folder: folder)
          return .stale
        }
        switch await self.finishAudioCompaction(ticket, verified: verified) {
        case .committed: return .committed
        case .stale: return .stale
        case .skipped: return .deferred
        case .blocked: return .blocked
        case .failed: return .failed
        }
      } catch MeetingAudioCompactor.PreparationError.noSavings {
        guard let self else { return .stale }
        return await self.recordCompactionDeclined(ticket)
      } catch is CancellationError {
        self?.abandonAudioCompaction(ticket)
        return .stale
      } catch {
        self?.abandonAudioCompaction(ticket)
        self?.deps.log("meeting compaction preparation failed error=\(type(of: error))")
        return .failed
      }
    }
    compactionWork[meetingID] = work
    let attempt = await work.value
    compactionWork[meetingID] = nil
    return attempt
  }

  /// #4989: saves that `ticket`'s meeting would save no bytes, so a relaunch does not encode it
  /// again. Holds the claim until the save answers, and saves only while the claim, the full
  /// eligibility and the claimed generation and segments still hold (a quit, deletion or new pass
  /// meanwhile makes it `.stale`, and so does a record write still on its way, an accepted rare
  /// extra encode). A running Save audio does not stop it (`isCompactionEligible(forDecline:)`). `.failed` when the save failed: logged without a user notice
  /// (no user action failed), the scheduler parks the meeting for this session and the next
  /// launch tries once more.
  private func recordCompactionDeclined(_ ticket: MeetingAudioCompactionTicket) async
    -> CompactionAttempt
  {
    let meetingID = ticket.meetingID
    defer { abandonAudioCompaction(ticket) }
    guard !Task.isCancelled, compactionClaims[meetingID] == ticket.claimID,
      isCompactionEligible(meetingID, forDecline: true), var record = live[meetingID],
      record.committedTranscriptGeneration == ticket.transcriptGeneration,
      record.segments == ticket.sourceSegments
    else { return .stale }
    record.compactionDeclined = MeetingCompactionDecline(
      transcriptGeneration: ticket.transcriptGeneration, segments: ticket.sourceSegments)
    // Not `persist`: its follow-ups are for recording and deletion, which eligibility excludes.
    let saved = await persistence.save(record, notifyFailure: false)
    deps.log("meeting compaction skipped reason=no_savings saved=\(saved)")
    return saved ? .noSavings : .failed
  }

  /// What one retirement of superseded originals did.
  enum AudioRetirement: Equatable, Sendable {
    /// These many originals were removed (0 when none was left: a resumed retirement).
    case removed(Int)
    /// Not now: no committed copy, other work owns the meeting, or it is playing.
    case refused
    /// Removal stopped part-way (or its folder sync failed); `removed` went, the rest stay.
    case failed(removed: Int)
  }

  /// Removes the recorder originals the meeting's committed inventory supersedes
  /// (`MeetingStore.removeSupersededPCM`, which re-hashes every committed file and every
  /// original before removing only originals that inventory names).
  ///
  /// #3147 PR4B: the scheduler calls it once per session per meeting with a committed copy, so
  /// it also resumes a retirement a quit or crash cut short. Repeatable: a relaunch retries only
  /// what is left and never publishes another inventory.
  func retireSupersededAudio(meetingID: UUID) async -> AudioRetirement {
    guard launched, launchTask == nil, !quitting, let inventory = committedAudio[meetingID],
      let record = live[meetingID], record.compressedAudio?.id == inventory.id,
      records[meetingID]?.compressedAudio?.id == inventory.id,
      record.isWritableByThisBuild, record.audioKept, !record.deletionRequested,
      !isActive(meetingID), !closeOwned.contains(meetingID), !unknownCommits.contains(meetingID),
      !hasUnresolvedTranscriptReceipt(meetingID), compactionClaims[meetingID] == nil,
      compactionWork[meetingID] == nil,
      playbackArbiter?.hasPlayer(.meeting(meetingID)) != true,
      !isExportingAudio(meetingID)
    else { return .refused }
    let hold = playbackArbiter?.beginDeletionHold(.meeting(meetingID))
    defer { hold?.release() }
    if let playbackArbiter {
      playbackArbiter.stopForDeletion(.meeting(meetingID))
      guard await playbackArbiter.waitForSilence(for: .meeting(meetingID)) else {
        return .failed(removed: 0)
      }
      guard launched, launchTask == nil, !quitting,
        let currentInventory = committedAudio[meetingID], currentInventory.id == inventory.id,
        let currentRecord = live[meetingID], currentRecord.compressedAudio?.id == inventory.id,
        records[meetingID]?.compressedAudio?.id == inventory.id,
        currentRecord.isWritableByThisBuild, currentRecord.audioKept,
        !currentRecord.deletionRequested,
        !isActive(meetingID), !closeOwned.contains(meetingID), !unknownCommits.contains(meetingID),
        !hasUnresolvedTranscriptReceipt(meetingID), compactionClaims[meetingID] == nil,
        compactionWork[meetingID] == nil,
        !playbackArbiter.hasPlayer(.meeting(meetingID)),
        !isExportingAudio(meetingID)
      else { return .refused }
    }
    let generation = record.committedTranscriptGeneration
    do {
      let removed = try await writer.run { store in
        try store.removeSupersededPCM(
          meeting: meetingID, expectedTranscriptGeneration: generation,
          inventoryID: inventory.id)
      }
      return .removed(removed)
    } catch MeetingStore.CompactionError.removalIncomplete(let removed, _, _) {
      deps.log("meeting compaction retirement incomplete removed=\(removed)")
      return .failed(removed: removed)
    } catch MeetingStore.CompactionError.retirementSyncFailed(let removed, _) {
      deps.log("meeting compaction retirement not durable removed=\(removed)")
      return .failed(removed: removed)
    } catch {
      deps.log("meeting compaction retirement refused error=\(Self.compactionLogCode(error))")
      return Self.isStaleCompaction(error) ? .refused : .failed(removed: 0)
    }
  }

  /// Withdraws the meeting's compaction claim and cancels its preparation. Synchronous, so a
  /// conflicting ingress withdraws publication authority before its first suspension.
  private func withdrawAudioCompaction(_ meetingID: UUID) {
    compactionClaims[meetingID] = nil
    compactionWork[meetingID]?.cancel()
  }

  /// Withdraws, then waits until the meeting's compaction has ended (a cancelled preparation
  /// has removed its own outputs; a publication already on the writer has landed).
  private func settleAudioCompaction(_ meetingID: UUID) async {
    withdrawAudioCompaction(meetingID)
    if let work = compactionWork[meetingID] {
      #if DEBUG
        compactionSettlesWaitingForTesting.insert(meetingID)
      #endif
      _ = await work.value
      #if DEBUG
        compactionSettlesWaitingForTesting.remove(meetingID)
      #endif
    }
  }

  #if DEBUG
    /// Meetings whose deletion is waiting for their compaction to end, so a test can see the
    /// wait itself.
    private(set) var compactionSettlesWaitingForTesting: Set<UUID> = []
  #endif

  /// A committed inventory becomes part of every copy of the record this session holds.
  private func adoptCommittedAudio(_ inventory: MeetingCompressedInventory, for meetingID: UUID) {
    persistence.adoptCommittedAudio(inventory, for: meetingID)
    publish()
  }

  /// On the writer: `record` with the inventory already committed on disk when it lacks one.
  nonisolated static func carryingCommittedAudio(_ record: MeetingRecord, store: MeetingStore)
    -> MeetingRecord
  {
    guard record.compressedAudio == nil,
      FileManager.default.fileExists(atPath: store.recordURL(for: record.id).path),
      let onDisk = try? store.load(id: record.id), let inventory = onDisk.compressedAudio
    else { return record }
    var carried = record
    carried.commitCompressedAudio(inventory)
    return carried
  }

  /// Removes compacted output no committed inventory names, at launch (never an original, a
  /// committed file or a document). A failure is logged; the files stay temporary.
  private func removeAbandonedCompaction(_ meetingID: UUID) async {
    do {
      let removed = try await writer.run {
        try $0.removeAbandonedCompactedAudio(meeting: meetingID)
      }
      if removed > 0 { deps.log("meeting compaction leftovers removed count=\(removed)") }
    } catch {
      deps.log("meeting compaction leftovers not removed error=\(type(of: error))")
    }
  }

  /// A store refusal that means the meeting changed under the claim (nothing to retry now).
  nonisolated static func isStaleCompaction(_ error: Error) -> Bool {
    switch error as? MeetingStore.CompactionError {
    case .staleGeneration?, .staleSegments?, .audioUnavailable?, .alreadyCompacted?: return true
    default: return error as? MeetingStore.StoreError == .meetingMissing
    }
  }

  /// A closed code for a publication failure, for the log (never a file name).
  nonisolated static func compactionLogCode(_ error: Error) -> String {
    switch error as? MeetingStore.CompactionError {
    case .audioUnavailable?: return "audio_unavailable"
    case .staleGeneration?: return "stale_generation"
    case .staleSegments?: return "stale_segments"
    case .alreadyCompacted?: return "already_compacted"
    case .invalidInventory?: return "invalid_inventory"
    case .missingFile?: return "missing_file"
    case .identityMismatch?: return "identity_mismatch"
    case .notCommitted?: return "not_committed"
    case .fileStepFailed(let stage, _, _)?: return "file_step_\(stage)"
    case .removalIncomplete?: return "removal_incomplete"
    case .retirementSyncFailed?: return "retirement_sync_failed"
    case nil: return String(describing: type(of: error))
    }
  }

  // MARK: - Audio service restart (#4934)

  /// Routes `kAudioHardwarePropertyServiceRestarted` to the active meeting recorder (if any) so
  /// any opening microphone or pending reopen is cancelled and microphone loss triggers reopen.
  func handleAudioServiceRestarted() {
    guard !quitting else { return }
    recorder?.handleAudioServiceRestarted()
  }

  // MARK: - Quit (R18)

  /// Synchronous: called from `applicationWillTerminate`. Closes admission, cancels the pass,
  /// stops capture and closes both files against one shared deadline. A file whose close did
  /// not finish in time stays owned by its queued close; launch recovery handles it.
  func prepareForTermination(deadline: DispatchTime = .now() + 1) {
    quitting = true
    // #4013 chunk 13A: speaker capture closes first; its final log is saved last, after audio,
    // the record and notes, within the same deadline.
    let speakerSessions: [(meetingID: UUID, session: CallSpeakerSession)] =
      [speakerSession].compactMap { $0 }
      + unsavedSpeakerSessions.map { (meetingID: $0.key, session: $0.value) }
    for entry in speakerSessions { entry.session.closeAdmission() }
    speakerSession = nil
    callerReads = [:]
    speakerMuteRules = nil
    unsavedSpeakerSessions = [:]
    // #4248: queued ahead of the microphone writer's close below.
    if let meetingID = muteFollow?.meetingID { endMuteFollow(meetingID) }
    // #4013 chunk 12B: ready attempts still waiting on their History publication send their
    // row now, with no naming facts (the publication's result is not known). A late
    // publication finds nothing to settle.
    for (meetingID, pending) in pendingEnded {
      settleEnded(meetingID, attemptID: pending.attemptID, speakerNaming: nil)
    }
    summaries?.prepareForTermination()
    queueTask?.cancel()
    job?.cancel()
    // #3147 PR4B: no compaction publishes after Quit; a cancelled preparation removes its own
    // outputs, and the next launch removes anything an exit left.
    audioCompaction?.stop()
    for meetingID in Array(compactionClaims.keys) { withdrawAudioCompaction(meetingID) }
    // #4097: Quit starts live-word cleanup without waiting; process exit frees any native model
    // still loaded (`TranscribeCppProcessExit`).
    deps.liveWords?.quit()
    guard let recorder, let meetingID = activeMeetingID, var record = live[meetingID] else {
      // Notes save whether or not anything records (R46), inside the same deadline.
      documents.flushForQuit(deadline: deadline)
      saveSpeakersForQuit(speakerSessions, deadline: deadline)
      endActivity()
      phase = .idle
      return
    }
    // Also a recorder whose Stop is still closing its files: that Stop's continuation returns
    // without writing once `quitting` is set.
    self.recorder = nil
    freezeStopReason(.quit, for: meetingID)
    let report = recorder.stopForQuit(deadline: deadline)
    adoptCallSoundSummary(report, for: meetingID)
    adoptMuteSummary(for: meetingID, health: recorder.microphoneHealth)
    finishSegmentSaves(meetingID, into: &record)
    apply(report, to: &record)
    if Self.anyCloseTimedOut(report) { closeOwned.insert(meetingID) }
    if record.state == .recording || record.state == .stopping {
      record.state = .interrupted
      record.wasInterrupted = true
      record.endedAt = Date()
      persistBounded(record, until: deadline)
    }
    // After the audio files and the record, which matter most, and before the same deadline.
    documents.flushForQuit(deadline: deadline)
    saveSpeakersForQuit(speakerSessions, deadline: deadline)
    endActivity()
    phase = .idle
  }

  /// #4013 chunk 13A: each session's final speaker log, written behind the writes already
  /// queued and never past `deadline`; one that does not start in time is withdrawn. A
  /// session whose final log was already saved has nothing to give.
  private func saveSpeakersForQuit(
    _ sessions: [(meetingID: UUID, session: CallSpeakerSession)], deadline: DispatchTime
  ) {
    for (meetingID, session) in sessions {
      guard let log = session.takeFinalLog() else { continue }
      _ = writer.runBounded(
        until: deadline, { try $0.saveCallSpeakers(log, meeting: meetingID) }, late: { _ in })
    }
  }

  // MARK: - Persistence and telemetry

  /// Writes `record` through the persistence owner (#4008 F11: it keeps the live and shown
  /// copies, orders the answers and rolls back a failed write). True when it was saved; false
  /// (and a visible notice) when it could not be, and the live copy then returns to what is on
  /// disk, unless a newer change was asked for since.
  @discardableResult
  private func persist(_ record: MeetingRecord, notifyFailure: Bool = true) async -> Bool {
    let record = recordingCheckpoint(record)
    guard await persistence.save(record, notifyFailure: notifyFailure) else { return false }
    // A deletion mark this write carried is durable now, so the meeting must go. It may be
    // one it copied from a Delete All mark still on its way that was then withdrawn or failed
    // (#4102 second pass): left alone, History would hide a meeting whose audio stays, and a
    // recording one would keep recording, until the next launch. A deletion already running
    // (its own marking write included) is left to finish.
    if record.deletionRequested, live[record.id]?.deletionRequested == true,
      !deleting.contains(record.id), !quitting
    {
      let meetingID = record.id
      Task { [weak self] in _ = await self?.delete(meetingID: meetingID) }
    }
    return true
  }

  /// `persist` bounded by `deadline` on the caller's thread, for the quit path, which cannot
  /// suspend. See `MeetingRecordPersistence.saveBounded` for the answers.
  @discardableResult
  private func persistBounded(
    _ record: MeetingRecord, until deadline: DispatchTime,
    lateSuccess: (@MainActor () -> Void)? = nil
  ) -> Bool {
    persistence.saveBounded(
      recordingCheckpoint(record), until: deadline, lateSuccess: lateSuccess)
  }

  private func persistWithinStatus(
    _ record: MeetingRecord, until deadline: DispatchTime,
    lateOutcome: (@MainActor (Bool) -> Void)? = nil
  ) async -> MeetingRecordPersistence.BoundedSaveStatus {
    await persistence.saveWithinStatus(
      recordingCheckpoint(record), until: deadline, lateOutcome: lateOutcome)
  }

  /// #4118: a meeting still recording is saved with its checkpoint (the newest segment per
  /// track), never a partial copy of its full list.
  private func recordingCheckpoint(_ record: MeetingRecord) -> MeetingRecord {
    guard let saves = segmentSaves[record.id] else { return record }
    var checkpoint = record
    checkpoint.segments = saves.checkpoint()
    return checkpoint
  }

  /// Ends a recording's in-memory list and puts every segment into `record`.
  private func finishSegmentSaves(_ meetingID: UUID, into record: inout MeetingRecord) {
    guard let saves = segmentSaves.removeValue(forKey: meetingID) else { return }
    record.segments = saves.finish()
  }

  private func discardSegmentSaves(_ meetingID: UUID) {
    _ = segmentSaves.removeValue(forKey: meetingID)?.finish()
  }

  private func workChanged() { deps.workChanged() }

  /// A Start refused before any meeting existed: its own attempt, ended at once.
  private func emitStartFailed(_ entryPoint: MeetingEntryPoint, microphone: MeetingTrackStatus) {
    deps.emitEnded(
      MeetingEndedTelemetry.startFailed(
        entryPoint: entryPoint, microphone: microphone, callSound: .off))
  }

  /// Sends the attempt's one `meeting.ended` row and closes it. Does nothing when no attempt
  /// is open for the meeting (it already ended), so a repeated callback, a second deletion or
  /// a deletion retried after a relaunch never sends a second row.
  private func endAttempt(
    _ record: MeetingRecord, outcome: MeetingEndedTelemetry.Outcome,
    result: MeetingTranscriptionJob.Result? = nil, gapCount: Int = 0,
    processingSeconds: Double = 0,
    summaryPlan: MeetingEndedTelemetry.SummaryPlan = .notApplicable, hasNotes: Bool? = nil
  ) {
    guard
      let frozen = closeAttempt(
        record, outcome: outcome, result: result, gapCount: gapCount,
        processingSeconds: processingSeconds, summaryPlan: summaryPlan, hasNotes: hasNotes)
    else { return }
    deps.emitEnded(frozen.event(speakerNaming: nil))
  }

  /// #4013 13B: starts the recording's one speaker session, whatever started the recording,
  /// with the talker rules frozen when they are read and the recorder's anchor. No call
  /// sources: no session. #4248: while mute following is on the session starts at once and
  /// reads the mute button; naming attaches to it when the rules arrive (no rules: naming
  /// stays off). With following off, the session waits for the rules as before.
  private func startSpeakerSession(meetingID: UUID, recorder: MeetingRecording) async {
    #if DEBUG
      defer { speakerSessionStartFinishedForTesting?(meetingID) }
    #endif
    guard deps.callSources != nil else { return }
    // Frozen first, whether or not names are on: a mute-only session reads with them too.
    // #4350: the Zoom words go inside the same frozen value (one load per recording, from
    // Zoom's installed files, so a recording started before Zoom opens has them too).
    let muteRules = await deps.muteRules()
    let zoomLabels = await deps.zoomLabels()
    guard case .recording(let current, _) = phase, current == meetingID, !quitting else { return }
    speakerMuteRules = (meetingID, muteRules.withZoomLabels(zoomLabels))
    if deps.muteFollowingEnabled() {
      makeSpeakerSession(meetingID: meetingID, recorder: recorder, rules: nil)
    }
    let rules = await deps.talkerRules()
    // Read again after the await: a Stop or another start meanwhile wins.
    guard case .recording(let current, _) = phase, current == meetingID, !quitting else { return }
    if let entry = speakerSession, entry.meetingID == meetingID {
      if let rules { entry.session.attachNaming(rules: rules.selected, bundled: rules.bundled) }
      return
    }
    guard let rules else { return }
    makeSpeakerSession(meetingID: meetingID, recorder: recorder, rules: rules)
  }

  /// Creates and starts the session, unless this recording already has one.
  private func makeSpeakerSession(
    meetingID: UUID, recorder: MeetingRecording,
    rules: (selected: TalkerRulesSnapshot, bundled: TalkerRules)?
  ) {
    guard let sources = deps.callSources,
      case .recording(let current, _) = phase, current == meetingID, !quitting,
      speakerSession == nil, let frozen = speakerMuteRules, frozen.meetingID == meetingID
    else { return }
    let timing = deps.speakerSessionTiming
    let session = CallSpeakerSession(
      anchor: recorder.anchor, rules: rules?.selected, bundled: rules?.bundled,
      dependencies: .init(
        sources: sources, capture: deps.captureCallApp, muteRules: frozen.rules,
        isTrusted: deps.isAccessibilityTrusted,
        isDictationIdle: { [weak self] in self?.deps.isDictationIdle() ?? false },
        save: { [weak self] log in
          guard let self else { return }
          try await self.writer.run { try $0.saveCallSpeakers(log, meeting: meetingID) }
          self.callLogVersions[meetingID, default: 0] += 1
        },
        log: { [weak self] line in self?.deps.log(line) }, lane: deps.speakerCaptureLane,
        hostTime: deps.hostTime, tick: timing.tick, settle: timing.settle,
        observerTick: timing.observerTick,
        muteFollowing: { [weak self] in self?.deps.muteFollowingEnabled() ?? false },
        muteBinding: { [weak self] binding in self?.muteBind(binding, meetingID: meetingID) },
        muteReading: { [weak self] copy in self?.muteRead(copy, meetingID: meetingID) },
        muteEvent: { [weak self] event in self?.muteCaptureEvent(event, meetingID: meetingID) },
        muteTick: { [weak self] in self?.muteSend(.advance, meetingID: meetingID) },
        selfProbe: deps.selfProbe,
        callerPanel: { [weak self] panel in self?.callerPanelRead(panel, meetingID: meetingID) }))
    speakerSession = (meetingID, session)
    deps.log("meeting speaker session started")
    session.start()
  }

  // MARK: - Mute following (#4248 plan §18)

  /// The recording's follower: its decisions run on the microphone writer's queue, before
  /// every release (`setSilenceClock`) and for every input (`applySilenceStep`).
  private func startMuteFollow(meetingID: UUID, recorder: MeetingRecording) {
    let gate = MeetingMuteGate(
      recording: meetingID,
      follower: MeetingMuteFollower(recording: meetingID, enabled: deps.muteFollowingEnabled()),
      publish: { [weak self] snapshot in
        Task { @MainActor [weak self] in self?.muteSnapshot(snapshot) }
      })
    recorder.setSilenceClock(gate.clock)
    muteFollow = MuteFollow(
      meetingID: meetingID, gate: gate, fence: .init(recording: meetingID))
    muteState = deps.muteFollowingEnabled() ? .unbound : .disabled
    muteMissed = .init()
    muteCallApp = nil
    muteCaptureCounts[meetingID] = MuteCaptureCounts()
    #if DEBUG
      if Self.muteTimingTrace {
        let base = CallSpeakerTimeline.liveTimebase
        deps.log("MEET_MUTE_TIMING_SCHEMA numer=\(base.numer) denom=\(base.denom)")
      }
    #endif
  }

  private func muteSend(_ input: MeetingMuteGate.Input, meetingID: UUID) {
    guard let follow = muteFollow, follow.meetingID == meetingID, let recorder else { return }
    recorder.applySilenceStep(follow.gate.step(input))
  }

  private func muteBind(_ binding: CallCaptureBinding?, meetingID: UUID) {
    if let binding, muteFollow?.meetingID == meetingID {
      muteFollow?.callApps[binding.generation] = binding.source.family
    }
    muteSend(
      binding.map { .bind($0.surface, generation: $0.generation) } ?? .unbind,
      meetingID: meetingID)
  }

  private func muteRead(_ copy: CallMuteCopy, meetingID: UUID) {
    muteCaptureCounts[meetingID]?.delivered += 1
    muteSend(.reading(MeetingMuteGate.Reading(copy, recording: meetingID)), meetingID: meetingID)
  }

  private func muteCaptureEvent(_ event: CallMuteCaptureEvent, meetingID: UUID) {
    guard muteCaptureCounts[meetingID] != nil else { return }
    switch event {
    case .started: muteCaptureCounts[meetingID]?.started += 1
    case .dictationSkip: muteCaptureCounts[meetingID]?.dictationSkip += 1
    case .noPermission: muteCaptureCounts[meetingID]?.noPermission += 1
    case .busySkip: muteCaptureCounts[meetingID]?.busySkip += 1
    case .staleDrop: muteCaptureCounts[meetingID]?.staleDrop += 1
    }
  }

  /// "Leave my voice out when I'm muted" was switched (`WisprBootstrapper`'s settings route).
  func muteFollowingChanged() {
    let on = deps.muteFollowingEnabled()
    guard let follow = muteFollow else { return }
    // The switch changed now: the host clock read here is observed time.
    let at = MeetingAcquisitionTime(
      recording: follow.meetingID, hostTicks: deps.hostTime(), provenance: .observed)
    muteSend(.setEnabled(on, at: at), meetingID: follow.meetingID)
    if let entry = speakerSession, entry.meetingID == follow.meetingID {
      entry.session.muteFollowingChanged()
    } else if on, let recorder {
      // No session ran without rules while following was off; one starts now, and naming
      // attaches if the rules arrive.
      let meetingID = follow.meetingID
      makeSpeakerSession(meetingID: meetingID, recorder: recorder, rules: nil)
      Task { [weak self] in
        guard let rules = await self?.deps.talkerRules(),
          let entry = self?.speakerSession, entry.meetingID == meetingID
        else { return }
        entry.session.attachNaming(rules: rules.selected, bundled: rules.bundled)
      }
    }
  }

  /// Every snapshot reaches the timing trace exactly once; only this recording's newest one,
  /// from the current call, reaches the live card and the meter.
  private func muteSnapshot(_ snapshot: MeetingMuteGate.Snapshot) {
    traceMute(snapshot)
    #if DEBUG
      muteSnapshotsDeliveredForTesting += 1
    #endif
    if snapshot.ended { muteCaptureCounts[snapshot.recording] = nil }
    guard var follow = muteFollow, follow.fence.accept(snapshot) else { return }
    muteFollow = follow
    muteState = snapshot.state
    muteMissed = snapshot.missed
    muteCallApp = snapshot.generation.flatMap { follow.callApps[$0] }
    recorder?.setMicrophoneMuted(snapshot.state == .muted)
  }

  #if DEBUG
    /// Whole microseconds of `duration`, for the timing receipt.
    static func micros(_ duration: Duration) -> Int64 {
      duration.components.seconds * 1_000_000 + duration.components.attoseconds / 1_000_000_000_000
    }
  #endif

  /// DEBUG timing receipt: one row per decided reading, and the summary from the `.end`
  /// decision itself, after every queued reading ran.
  private func traceMute(_ snapshot: MeetingMuteGate.Snapshot) {
    #if DEBUG
      guard Self.muteTimingTrace else { return }
      if let trace = snapshot.trace {
        let c = trace.copy
        deps.log(
          "MEET_MUTE_TIMING seq=\(snapshot.seq) gen=\(c.generation) surface=\(c.surface.rawValue) T=\(c.copyStart) E=\(c.copyEnd) complete=\(c.completeness == .complete ? 1 : 0) nodes=\(c.nodes) M=\(c.received) D=\(trace.delivered.hostTicks) C=\(trace.released?.hostTicks ?? 0) outcome=\(trace.outcome) reading=\(c.reading.rawValue) state=\(snapshot.state) completeness=\(c.completeness) failed=\(c.failedReads) tolerated=\(c.toleratedFailures) msgs=\(c.cost.messages) msg_us=\(Self.micros(c.cost.messageTime)) kinds=\(CallAXCopyCost.Kind.allCases.map { "\($0.rawValue):\(c.cost.byKind[$0]?.messages ?? 0):\(Self.micros(c.cost.byKind[$0]?.time ?? .zero))" }.joined(separator: ",")) win=\(c.cost.windows.map { "\($0.nodes):\($0.ticks):\($0.messages):\(Self.micros($0.messageTime))" }.joined(separator: ","))"
        )
      }
      if snapshot.ended {
        let t = snapshot.totals
        let k = muteCaptureCounts[snapshot.recording] ?? MuteCaptureCounts()
        deps.log(
          "MEET_MUTE_TIMING_SKIPS started=\(k.started) delivered=\(k.delivered) busy=\(k.busySkip) dictation=\(k.dictationSkip) no_permission=\(k.noPermission) stale_drop=\(k.staleDrop) decided=\(t.readings) applied=\(t.applied) stale_at_delivery=\(t.staleAtDelivery) ignored=\(t.ignored) inactive=\(t.inactive) missed_events=\(snapshot.missed.events) kept_ticks=\(snapshot.missed.keptTicks) silenced_ticks=\(snapshot.missed.silencedTicks)"
        )
      }
    #endif
  }

  /// DEBUG timing receipt: the microphone writer's final silence counts, read after its close,
  /// so audio judged late or intervals left out by a full hold are part of the receipt.
  private func traceMuteWriter(_ health: MeetingTrackWriter.Health?) {
    #if DEBUG
      guard Self.muteTimingTrace, let health else { return }
      deps.log(
        "MEET_MUTE_TIMING_WRITER silenced_frames=\(health.silencedFrames) late_frames=\(health.silenceLateFrames) interval_overflows=\(health.silenceIntervalOverflows) dropped_frames=\(health.droppedFrames) failed=\(health.failed ? 1 : 0)"
      )
    #endif
  }

  /// Closes the open stretch at its last muted reading, queued on the microphone writer ahead
  /// of anything the caller does next (its close). The `.end` decision still reports to the
  /// timing trace; the live card stops following now.
  private func endMuteFollow(_ meetingID: UUID) {
    guard let follow = muteFollow, follow.meetingID == meetingID else { return }
    stoppingMuteFollows[meetingID] = (follow.gate, deps.muteFollowingEnabled())
    if let recorder {
      recorder.applySilenceStep(follow.gate.step(.end))
      recorder.setMicrophoneMuted(false)
    } else {
      // No writer to run the end step: no summary will come.
      muteCaptureCounts[meetingID] = nil
    }
    muteFollow = nil
    muteState = nil
    muteCallApp = nil
  }

  #if DEBUG
    /// The DEBUG mute timing trace (`EW_MEET_MUTE_TIMING=1`). Host ticks only; no names,
    /// titles, addresses or Accessibility text.
    private static let muteTimingTrace =
      ProcessInfo.processInfo.environment["EW_MEET_MUTE_TIMING"] == "1"
  #endif

  /// The meeting's speaker session, removed from the coordinator; nil when it has none.
  /// #4355 PR C: the host time `meetingID`'s timeline starts at while it records (the recorder
  /// anchor both the track writer and the call-app log count from), for live names.
  func liveRecordingAnchor(meetingID: UUID) -> UInt64? {
    guard case .recording(let current, _) = phase, current == meetingID else { return nil }
    return recorder?.anchor
  }

  /// #3147 PR4A: how far into its recorded timeline `meetingID` is now, from the recorder's
  /// host-time anchor (the clock the track writer counts audio from), so a note typed while
  /// recording seeks to the audio heard then. Nil when that meeting is not recording.
  func recordingPositionMs(meetingID: UUID) -> Int? {
    guard let anchor = liveRecordingAnchor(meetingID: meetingID) else { return nil }
    let now = deps.hostTime()
    guard now >= anchor else { return 0 }
    return Int(AudioConvertHostTimeToNanos(now - anchor) / 1_000_000)
  }

  /// #4355 PR C: the call-app speaker log collected so far for `meetingID` while it records, for
  /// live names; nil for any other meeting or when none is being read.
  func liveCallSpeakerLog(meetingID: UUID) -> CallSpeakerLog? {
    guard let current = speakerSession, current.meetingID == meetingID else { return nil }
    return current.session.currentLog
  }

  private func takeSpeakerSession(_ meetingID: UUID) -> CallSpeakerSession? {
    // #5466: frozen before the session goes, so no later capture can change it.
    if let reads = callerReads.removeValue(forKey: meetingID), reads.qualified {
      openAttempts[meetingID]?.callerRead = !reads.parties.isEmpty
    }
    if speakerMuteRules?.meetingID == meetingID { speakerMuteRules = nil }
    guard let current = speakerSession, current.meetingID == meetingID else { return nil }
    speakerSession = nil
    return current.session
  }

  /// Closes the attempt and freezes its terminal facts, or nil when no attempt is open for the
  /// meeting. Sends nothing.
  private func closeAttempt(
    _ record: MeetingRecord, outcome: MeetingEndedTelemetry.Outcome,
    result: MeetingTranscriptionJob.Result? = nil, gapCount: Int = 0,
    processingSeconds: Double = 0,
    summaryPlan: MeetingEndedTelemetry.SummaryPlan = .notApplicable, hasNotes: Bool? = nil
  ) -> FrozenEnded? {
    wordSnapshots.removeValue(forKey: record.id)
    guard let facts = openAttempts.removeValue(forKey: record.id) else { return nil }
    lastAttemptFacts[record.id] = facts
    return FrozenEnded(
      outcome: outcome, facts: facts,
      durationSeconds: Double(record.recordedDurationMs) / 1000,
      microphoneTrack: record.trackStatus[.microphone] ?? .off,
      callSoundTrack: record.trackStatus[.callSound] ?? .off,
      engine: result?.resolved.resolvedEngine ?? facts.resolvedEngine,
      speakerCount: result?.composition.speakerCount ?? 0,
      processingSeconds: processingSeconds,
      audioSeconds: result?.audioSeconds ?? 0,
      yieldCount: result?.yieldCount ?? 0,
      gapCount: gapCount,
      stoppedEarlyPieces: result?.stoppedEarlyPieces,
      echoHiddenCount: result?.composition.echoTurnIDs.count ?? 0,
      summaryPlan: summaryPlan,
      // The notes this session knows (typed, or read at launch); a meeting without a folder
      // has none (R54). A deletion passes what it read before forgetting them.
      hasNotes: hasNotes ?? !documents.notes(record.id).isEmpty)
  }

  /// #4013 chunk 12B: sends a ready attempt's waiting `meeting.ended` row once. Only the
  /// attempt it was frozen for settles it, so a late callback from an older attempt never
  /// sends a newer attempt's row; a second call does nothing.
  private func settleEnded(
    _ meetingID: UUID, attemptID: UUID, speakerNaming: SpeakerNamingSummary?
  ) {
    guard let pending = pendingEnded[meetingID], pending.attemptID == attemptID else { return }
    pendingEnded[meetingID] = nil
    deps.emitEnded(pending.event.event(speakerNaming: speakerNaming))
  }

  /// #4013 chunk 12B: the naming pass the History write summarizes, from the pass's own
  /// result. Nil when the pass did not name (no naming result). Missing evidence on a meeting
  /// started for a call app, or evidence that could not be used, is `unavailable`; missing
  /// evidence otherwise says nothing, since it never proves the meeting was not a call.
  static func namingPass(result: MeetingTranscriptionJob.Result, record: MeetingRecord)
    -> SpeakerNamingPass?
  {
    guard let naming = result.naming else { return nil }
    switch naming.evidence {
    case .usable(let log):
      return naming.result.pass(log: log)
    case .unusable:
      return .abstained(surface: nil, outcome: .unavailable)
    case .absent:
      return .abstained(surface: nil, outcome: record.callApp == nil ? nil : .unavailable)
    }
  }
}

/// #4799: one meeting's saved audio inventory, frozen when History's Save audio was admitted.
/// Equal only when every track lists the same files with the same starts and frame counts and
/// the length is the same, so a recovery that rewrote the inventory is seen at commit.
struct MeetingAudioExportSnapshot: Sendable, Equatable {
  let meetingID: UUID
  /// The recorder's list, frame counts included: a recovery that rewrote it is seen at commit
  /// even when the source (which reads a recorder file's length from the file) is unchanged.
  let segments: [MeetingTrackKind: [MeetingSegmentInfo]]
  /// What playback would read now: the recorder's files, or a committed compacted copy through
  /// recovery. Compared whole, so a commit or a recovery that changed the audio is seen.
  let source: MeetingPlaybackSource
}
