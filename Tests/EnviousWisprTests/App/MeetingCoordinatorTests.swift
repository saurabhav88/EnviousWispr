import AVFoundation
import Darwin
import CoreAudio
import Foundation
import Observation
import Testing
import os

@testable import EnviousWisprAppKit
@testable import EnviousWisprAudio
@testable import EnviousWisprCore
@testable import EnviousWisprLivePreview
@testable import EnviousWisprPipeline
@testable import EnviousWisprPostProcessing
@testable import EnviousWisprServices
@testable import EnviousWisprStorage
import EnviousWisprAppKitTestSupport
import EnviousWisprNoteApps

/// #3972 C4a: when these fail, a meeting records twice, a Stop or quit misses a recording that
/// is still starting, a meeting shows "ready" without its History row, a deleted meeting comes
/// back, a crash loses a meeting, or a damaged file is read while its close still owns it.
@MainActor
@Suite("MeetingCoordinator", .tags(.productOutcome), .timeLimit(.minutes(1)))
struct MeetingCoordinatorTests {

  // MARK: - Fakes

  @MainActor
  @Observable
  final class FakeRecorder: MeetingRecording {
    enum Start {
      case succeed(callSound: MeetingTrackStatus)
      /// The microphone is lost after it delivered audio.
      case fail
      /// The microphone never delivers: nothing reaches disk.
      case failEmpty
      /// Parks until `stop` or `stopForQuit`, then reports that the stop took over.
      case hold
      /// #4601: the microphone did not answer (the recorder passes that error on unchanged).
      case failNotResponding
    }

    let configuration: MeetingRecorder.Configuration
    var start: Start
    var report = MeetingRecorder.StopReport(microphone: .finalized, callSound: nil)
    private(set) var stopCalls = 0
    private(set) var quitDeadline: DispatchTime?
    private(set) var startParked = false
    /// When set, `stop` waits on it: the files are still closing.
    @ObservationIgnored var stopGate: Gate?
    @ObservationIgnored private var held: CheckedContinuation<Void, Never>?

    @ObservationIgnored var onSegment: MeetingRecorder.SegmentHandler = { _, _ in }

    init(configuration: MeetingRecorder.Configuration, start: Start) {
      self.configuration = configuration
      self.start = start
    }

    static let echoProvenance = MeetingEchoProvenance(
      library: "webrtc-audio-processing 2.1 846fe90 ew-4355.3", configuration: "test")

    func start() async throws -> MeetingRecorder.StartResult {
      if case .failEmpty = start {
        throw MeetingRecorder.RecorderError.microphoneUnavailable("no_device")
      }
      if case .failNotResponding = start {
        throw AudioError.microphoneNotResponding(source: "HALDeviceInputSource.prepare.timed_out")
      }
      // Real audio in the real meeting folder: what processing reads.
      try MeetingAudioFixture.writeSegment(
        in: configuration.folder, index: 1, startMs: 0, frames: 16_000)
      switch start {
      case .succeed(let callSound):
        // #4355 PR B: as the real recorder, provenance only when the call sound was captured.
        return MeetingRecorder.StartResult(
          microphone: .captured, callSound: callSound,
          echoProvenance: callSound == .captured ? Self.echoProvenance : nil)
      case .fail, .failEmpty, .failNotResponding:
        throw MeetingRecorder.RecorderError.microphoneUnavailable("microphone_lost")
      case .hold:
        await withCheckedContinuation { continuation in
          held = continuation
          startParked = true
        }
        throw MeetingRecorder.RecorderError.stoppedDuringStart
      }
    }

    func stop() async -> MeetingRecorder.StopReport {
      stopCalls += 1
      events.append("stop")
      releaseStart()
      await stopGate?.wait()
      return report
    }

    /// Runs inside `stopForQuit`, on the main actor, while quit is still running.
    @ObservationIgnored var onStopForQuit: () -> Void = {}

    func stopForQuit(deadline: DispatchTime) -> MeetingRecorder.StopReport {
      quitDeadline = deadline
      onStopForQuit()
      releaseStart()
      return report
    }

    private func releaseStart() {
      held?.resume()
      held = nil
    }

    var boundMicrophoneUID: String? { "fake-mic" }
    var microphoneLevel: Float { 0 }
    var callSoundLevel: Float { 0 }
    @ObservationIgnored var liveSamples: MeetingRecorder.LiveSamplesObserver?
    /// #4013 chunk 13A: the host time the stand-in's timeline starts at.
    var anchor: UInt64 = mach_absolute_time()

    /// #4248: the mute steps sent, in order, run only when a test asks; `events` interleaves
    /// them with `stop` so order can be checked.
    @ObservationIgnored private(set) var steps: [MeetingSilenceStep] = []
    @ObservationIgnored private(set) var clock: MeetingSilenceStep?
    @ObservationIgnored private(set) var events: [String] = []
    @ObservationIgnored private(set) var mutedMeter: [Bool] = []
    func applySilenceStep(_ step: @escaping MeetingSilenceStep) {
      steps.append(step)
      events.append("step")
    }
    func setSilenceClock(_ step: MeetingSilenceStep?) { clock = step }
    func setMicrophoneMuted(_ muted: Bool) { mutedMeter.append(muted) }
    /// #4248: the writer counters a test sets for the silenced share.
    @ObservationIgnored var microphoneHealth: MeetingTrackWriter.Health?
    /// Runs every step not run yet at (`now`, `released`), as the writer queue would; returns
    /// the last intervals any of them installed.
    @ObservationIgnored private var stepsRun = 0
    /// Runs the steps at `indices` in the order given, outside `runSteps`' bookkeeping, so a
    /// test can deliver an older step after newer ones.
    func runSteps(at indices: [Int], now: UInt64, released: UInt64 = 0) {
      let (now, released) = queueTimes(now: now, released: released)
      for index in indices { _ = steps[index](now, released) }
    }
    @discardableResult
    func runSteps(now: UInt64, released: UInt64 = 0) -> [MeetingSilenceInterval]? {
      let (now, released) = queueTimes(now: now, released: released)
      var last: [MeetingSilenceInterval]?
      while stepsRun < steps.count {
        if let intervals = steps[stepsRun](now, released) { last = intervals }
        stepsRun += 1
      }
      return last
    }

    /// The writer queue's view: its clock (observed) and C (nil before the first release), in
    /// this recording.
    private func queueTimes(now: UInt64, released: UInt64)
      -> (MeetingAcquisitionTime, MeetingAcquisitionTime?)
    {
      let id = configuration.meetingID
      return (
        MeetingAcquisitionTime(recording: id, hostTicks: now, provenance: .observed),
        released == 0
          ? nil : MeetingAcquisitionTime(recording: id, hostTicks: released, provenance: .estimated)
      )
    }
  }

  @MainActor
  @Observable
  final class FakeJob: MeetingProcessing {
    var behavior:
      @MainActor (MeetingTranscriptionJob.CheckpointAccess?) async throws ->
        MeetingTranscriptionJob.Result
    private(set) var cancelled = false
    private(set) var runs = 0
    private(set) var receivedTracks: [MeetingTrackKind: MeetingTrackAudio] = [:]
    /// #4355 PR B: the microphone copy each run was told it reads, in order.
    private(set) var receivedMicrophoneCopies: [MeetingMicrophoneCopy] = []
    /// #4105: the transcript language each run was given, in order.
    private(set) var receivedLanguages: [String?] = []
    private(set) var receivedAttempts: [MeetingAttemptConfiguration] = []
    private(set) var receivedMissingAudio: [MeetingTrackKind: [MeetingTranscriptionJob.MissingAudio]] =
      [:]
    /// #4013 chunk 12A: the saved speaker evidence each run was given, in order.
    private(set) var receivedCallSpeakers: [MeetingCallSpeakerEvidence] = []
    /// #4578: the resolution the coordinator built this job with; when set, the result is
    /// stamped from it as the real job does.
    var resolution: MeetingEngineResolution?
    var isEngineResident = false
    var isUnitInFlight = false
    var isOwnModelResident = false
    var onWaitingForDictation: (@MainActor (Bool) -> Void)?

    init(
      behavior: @escaping @MainActor (MeetingTranscriptionJob.CheckpointAccess?) async throws
        -> MeetingTranscriptionJob.Result
    ) {
      self.behavior = behavior
    }

    func run(
      tracks: [MeetingTrackKind: MeetingTrackAudio], microphoneCopy: MeetingMicrophoneCopy,
      language: String?,
      checkpoint access: MeetingTranscriptionJob.CheckpointAccess?,
      missingAudio: [MeetingTrackKind: [MeetingTranscriptionJob.MissingAudio]],
      callSpeakers: MeetingCallSpeakerEvidence,
      onStage: @escaping @MainActor (MeetingTranscriptionJob.Stage) -> Void,
      attempt: MeetingAttemptConfiguration
    ) async throws -> MeetingTranscriptionJob.Result {
      runs += 1
      receivedCallSpeakers.append(callSpeakers)
      receivedTracks = tracks
      receivedMicrophoneCopies.append(microphoneCopy)
      receivedLanguages.append(language)
      receivedAttempts.append(attempt)
      receivedMissingAudio = missingAudio
      onStage(.composing)
      // The real job resolves the attempt it was given, stamped from its resolution.
      let result = try await behavior(access)
      if let resolution { return result.resolving(attempt, resolution: resolution, language: language) }
      return result.resolving(attempt)
    }

    func cancel() { cancelled = true }
  }

  /// Holds the next `meeting.json` write on its worker thread once armed (bounded).
  final class WriteGate: Sendable {
    private let armed = OSAllocatedUnfairLock(initialState: false)
    private let failures = OSAllocatedUnfairLock(initialState: 0)
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    /// Set when a held write waited out its 10 s bound: the test never released it in time.
    let timedOut = OSAllocatedUnfairLock(initialState: false)

    func arm() { armed.withLock { $0 = true } }

    /// The next `count` writes fail.
    func failNext(_ count: Int) { failures.withLock { $0 = count } }

    private let failing = OSAllocatedUnfairLock<[@Sendable (MeetingRecord) -> Bool]>(
      initialState: [])
    /// Writes of records matching `predicate` fail, whenever they run.
    func failWrites(where predicate: @escaping @Sendable (MeetingRecord) -> Bool) {
      failing.withLock { $0.append(predicate) }
    }

    func failWrites(inState state: MeetingState) { failWrites { $0.state == state } }

    private let landing = OSAllocatedUnfairLock<[@Sendable (MeetingRecord) -> Bool]>(
      initialState: [])
    /// #3973 C2: the next write of a record matching `predicate` lands on disk, then reports
    /// failure (a sync that failed after the file was replaced). Once only: a write that
    /// `onLandingFailure` starts must not fail again, or each failure starts another.
    func failAfterLanding(where predicate: @escaping @Sendable (MeetingRecord) -> Bool) {
      landing.withLock { $0.append(predicate) }
    }

    /// Runs on the writer's thread as a landed write is about to report its failure.
    let onLandingFailure = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    func failIfLandingFails(_ record: MeetingRecord) throws {
      let matched = landing.withLock { predicates -> Bool in
        guard let index = predicates.firstIndex(where: { $0(record) }) else { return false }
        predicates.remove(at: index)
        return true
      }
      if matched {
        onLandingFailure.withLock { $0 }?()
        throw InjectedFailure()
      }
    }

    /// Every record written, in write order.
    let written = OSAllocatedUnfairLock<[MeetingRecord]>(initialState: [])

    func failIfInFailingState(_ record: MeetingRecord) throws {
      if failing.withLock({ $0 }).contains(where: { $0(record) }) { throw InjectedFailure() }
    }

    struct InjectedFailure: Error {}

    func failIfAsked() throws {
      let fail = failures.withLock { value -> Bool in
        guard value > 0 else { return false }
        value -= 1
        return true
      }
      if fail { throw InjectedFailure() }
    }

    private let holdPredicate = OSAllocatedUnfairLock<(@Sendable (MeetingRecord) -> Bool)?>(
      initialState: nil)
    /// Holds the first later write of a record matching `predicate`, like `arm()`.
    func holdNext(where predicate: @escaping @Sendable (MeetingRecord) -> Bool) {
      holdPredicate.withLock { $0 = predicate }
    }

    func passIfHeld(_ record: MeetingRecord) {
      let hold = holdPredicate.withLock { predicate -> Bool in
        guard let match = predicate, match(record) else { return false }
        predicate = nil
        return true
      }
      guard hold else { return }
      entered.signal()
      if release.wait(timeout: .now() + 10) == .timedOut { timedOut.withLock { $0 = true } }
    }

    func passIfArmed() {
      let hold = armed.withLock { value -> Bool in
        defer { value = false }
        return value
      }
      guard hold else { return }
      entered.signal()
      if release.wait(timeout: .now() + 10) == .timedOut { timedOut.withLock { $0 = true } }
    }
  }

  /// A one-shot gate the job parks on, observable so a test waits for "parked".
  @MainActor
  @Observable
  final class Gate {
    private(set) var parked = false
    @ObservationIgnored private var continuation: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var opened = false

    func wait() async {
      guard !opened else { return }
      await withCheckedContinuation { continuation in
        self.continuation = continuation
        parked = true
      }
    }

    func open() {
      opened = true
      continuation?.resume()
      continuation = nil
    }
  }

  @MainActor
  @Observable
  final class Harness {
    let root: URL
    let store: MeetingStore
    var recorders: [FakeRecorder] = []
    var jobs: [FakeJob] = []
    var recorderStart: FakeRecorder.Start = .succeed(callSound: .off)
    var jobBehavior:
      @MainActor (MeetingTranscriptionJob.CheckpointAccess?) async throws ->
        MeetingTranscriptionJob.Result = { _ in
          MeetingCoordinatorTests.result()
        }
    var saved: [Transcript] = []
    var wordLookups: WordCorrector.Lookups?
    var afterPlainSave: (@MainActor (Transcript, WordCorrector.Lookups) async -> Void)?
    /// Every History save asked for, recorded before anything can fail it.
    var saveRequests: [Transcript] = []
    /// The meeting's saved state at the moment its History row was written.
    var stateAtSave: [MeetingState] = []
    var saveError: Error?
    /// #3973 C2: History's row files as `durableHistoryRow` reads them, and its read failure.
    var historyFiles: [UUID: Transcript] = [:]
    var historyReadError: Error?
    /// When set, `durableHistoryRow` waits on it.
    var historyReadGate: Gate?
    /// #3973 C2: while set, the commit receipt's write fails with it (a commit that never
    /// began). Read on the file writer's queue, so behind a lock.
    let receiptError = OSAllocatedUnfairLock<CocoaError?>(initialState: nil)
    /// When set, the History save waits on it (a slow durable write).
    var saveGate: Gate?
    /// When set, recovery blocks its worker thread until signalled (bounded).
    var recoveryHold: DispatchSemaphore?
    var checkpointHold: DispatchSemaphore?
    let checkpointEntered = DispatchSemaphore(value: 0)
    /// Signalled when a held recovery read begins: the coordinator has counted it by then (#4031).
    let recoveryEntered = DispatchSemaphore(value: 0)
    let writeGate = WriteGate()
    var removedRows: [UUID] = []
    /// What `meetingRowIDs` answers per meeting.
    var meetingRows: [UUID: [UUID]] = [:]
    var removeError: Error?
    /// #4075 S1: when set, a History row removal waits on it (a removal queued in History).
    var removeGate: Gate?
    /// Every `meeting.ended` row the coordinator sent, in order.
    var ended: [MeetingEndedTelemetry] = []
    /// #4013 chunk 12B: the naming pass each History save was given, in order.
    var namingPasses: [SpeakerNamingPass?] = []
    /// Runs as each row is sent, to read state at that exact moment.
    var onEnded: (@MainActor (MeetingEndedTelemetry) -> Void)?
    var settles = true
    /// The call-sound setting (shown inverted as "Record only my voice") as the coordinator reads it.
    var callSound = false
    /// When set, the dictation-settle wait at Start parks on it.
    var settleGate: Gate?
    /// #4017 R11, #4286: the calendar event a Start's lookup returns, and a gate it parks on.
    var calendar: CalendarEventSnapshot?
    /// #4012: what the detected-Start check answers.
    var detectedWanted = true
    /// When set, answers the detected-Start checks in order (then `detectedWanted`).
    var detectedAnswers: [Bool] = []
    /// When set, each detected-Start check waits for it.
    var detectedGate: Gate?
    /// #4124: the newest recorder's failure handler, as the coordinator gave it.
    var recorderFailure: MeetingRecorder.FailureHandler?
    /// #4124: runs inside each detected-Start check before it answers.
    var onDetectedCheck: (@MainActor () async -> Void)?
    var calendarGate: Gate?
    var calendarLookups: [Date] = []
    var freeBytes: Int64? = 50_000_000_000
    /// #4118: how many times the coordinator read the free space (once per segment update).
    var freeBytesReads = 0
    /// #4893: when set, the next free-space read parks on it (then it is cleared).
    var freeBytesGate: Gate?
    /// #4893: meetings whose segment update returned (the coordinator's own signal).
    var segmentsFinalized: [UUID] = []
    /// #4105: the transcript language Settings holds now (`meetingLanguageMode`).
    var language: LanguageMode = .auto
    var activitiesBegun = 0
    var activitiesEnded = 0
    var logs: [String] = []
    var workChanges = 0
    var settleCalls = 0
    /// #4578: the Transcript engine setting a Start reads.
    var transcriptEngine: MeetingEngineChoice = .parakeet
    /// #4578: what the engine resolution answers; nil keeps the requested engine.
    var resolveEngine: (@MainActor (MeetingAttemptConfiguration) async -> MeetingEngineResolution?)?
    var isSetUp = true
    var checkMicrophone: (@MainActor () async -> PermissionQueryOutcome<AVAuthorizationStatus>)?
    var micChecks = 0
    @ObservationIgnored lazy var coordinator = MeetingCoordinator(dependencies: dependencies())

    init() throws {
      root = TestTemporaryDirectory.url
        .appendingPathComponent("MeetingCoordinatorTests-\(UUID().uuidString)", isDirectory: true)
      store = MeetingStore(root: root)
      try store.prepareRoot()
    }

    /// #4075 S1: a harness on a COPY of another harness's meeting files, for a relaunch that
    /// must not share files with the run it recovers from.
    init(copying source: URL) throws {
      root = TestTemporaryDirectory.url
        .appendingPathComponent("MeetingCoordinatorTests-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.copyItem(at: source, to: root)
      store = MeetingStore(root: root)
      try store.prepareRoot()
    }

    /// #4075 S1: when set, the History save also goes through this real History coordinator's
    /// durable write, after `saveGate` and `saveError`.
    var history: TranscriptCoordinator?

    /// The closures hold the harness strongly on purpose: a pass still draining after a test's
    /// last assertion must never read a freed harness. One harness per test, never reused.
    func dependencies() -> MeetingCoordinator.Dependencies {
      var dependencies = makeDependencies()
      dependencies.meetingLanguage = { [self] in language }
      // Read live, so a test can change the downloaded engines between passes.
      let requestedOnly = dependencies.resolveEngine
      dependencies.resolveEngine = { [self] attempt in
        if let resolveEngine { return await resolveEngine(attempt) }
        return await requestedOnly(attempt)
      }
      dependencies.isSetUp = { [self] in isSetUp }
      if checkMicrophone != nil {
        dependencies.checkMicrophone = { [self] in
          micChecks += 1
          guard let checkMicrophone else { return .value(.authorized) }
          return await checkMicrophone()
        }
      }
      dependencies.meetingTranscriptEngine = { [self] in transcriptEngine }
      dependencies.liveVocabulary = { [self] in
        LivePreviewVocabulary(lookups: wordLookups, contextualPhrases: [], dictionaryEnabled: wordLookups != nil)
      }
      dependencies.correctTranscript = { [self] row, lookups, _, _ in
        await afterPlainSave?(row, lookups)
      }
      // #4356: a test never presses a real Zoom button.
      dependencies.selfProbe = { _, _, _, _ in .refused(.notFound, elapsedMs: 0) }
      return dependencies
    }

    private func makeDependencies() -> MeetingCoordinator.Dependencies {
      MeetingCoordinator.Dependencies(
        store: store,
        makeRecorder: { [self] configuration, onSegment, onFailure in
          let recorder = FakeRecorder(configuration: configuration, start: recorderStart)
          recorder.onSegment = onSegment
          recorderFailure = onFailure
          recorders.append(recorder)
          return recorder
        },
        makeJob: { [self] resolution in
          let job = FakeJob(behavior: jobBehavior)
          if self.resolveEngine != nil { job.resolution = resolution }
          jobs.append(job)
          return job
        },
        microphoneSelection: { (nil, [:]) },
        captureCallSound: { [self] in callSound },
        microphoneAuthorized: { true },
        settleDictationHold: { [self] in
          settleCalls += 1
          await settleGate?.wait()
          return settles
        },
        freeDiskBytes: { [self] in
          freeBytesReads += 1
          if let gate = freeBytesGate {
            freeBytesGate = nil
            await gate.wait()
          }
          return freeBytes
        },
        cachedFreeDiskBytes: { [self] in freeBytes },
        meetingCalendarAtStart: { [self] startedAt in
          calendarLookups.append(startedAt)
          await calendarGate?.wait()
          return calendar
        },
        detectedStartWanted: { [self] in
          await detectedGate?.wait()
          await onDetectedCheck?()
          return detectedAnswers.isEmpty ? detectedWanted : detectedAnswers.removeFirst()
        },
        saveTranscript: { [self] transcript, naming in
          saveRequests.append(transcript)
          namingPasses.append(naming)
          if let meetingID = transcript.meetingID {
            stateAtSave.append(try store.load(id: meetingID).state)
          }
          await saveGate?.wait()
          if let saveError { throw saveError }
          var summary: SpeakerNamingSummary?
          var savedRow = transcript
          if let history {
            summary = try await history.saveAndShowDurably(
              transcript, naming: naming, didPublish: { savedRow = $0 })
          }
          saved.append(transcript)
          return (savedRow, summary)
        },
        durableHistoryRow: { [self] id in
          await historyReadGate?.wait()
          if let historyReadError { throw historyReadError }
          return historyFiles[id]
        },
        removeTranscriptRow: { [self] id in
          await removeGate?.wait()
          if let removeError { throw removeError }
          removedRows.append(id)
        },
        meetingRowIDs: { [self] id in meetingRows[id] ?? [] },
        emitEnded: { [self] event in
          ended.append(event)
          onEnded?(event)
        },
        log: { [self] line in logs.append(line) },
        workChanged: { [self] in workChanges += 1 },
        beginActivity: { [self] in
          activitiesBegun += 1
          return NSObject()
        },
        endActivity: { [self] _ in activitiesEnded += 1 },
        recoverFolder: { [recoveryHold, recoveryEntered] folder, inventory in
          if let recoveryHold {
            recoveryEntered.signal()
            _ = recoveryHold.wait(timeout: .now() + 10)
          }
          return MeetingTrackRecovery.recover(
            folder: folder, inventory: inventory, identity: MeetingStore.audioFileIdentity(at:))
        },
        saveCheckpoint: { [checkpointHold, checkpointEntered] store, checkpoint in
          if let checkpointHold {
            checkpointEntered.signal()
            _ = checkpointHold.wait(timeout: .now() + 10)
          }
          try store.save(checkpoint)
        },
        writeCommitReceipt: { [receiptError] store, receipt in
          if let error = receiptError.withLock({ $0 }) { throw error }
          try store.saveTranscriptReplacement(receipt)
        },
        writeRecord: { [writeGate] store, record in
          writeGate.passIfArmed()
          writeGate.passIfHeld(record)
          try writeGate.failIfAsked()
          try writeGate.failIfInFailingState(record)
          try store.save(record)
          writeGate.written.withLock { $0.append(record) }
          try writeGate.failIfLandingFails(record)
        })
    }

    func checkpointURL(_ meetingID: UUID) -> URL {
      MeetingProcessingCheckpointStore(meetingFolder: store.folder(for: meetingID)).fileURL
    }
  }

  static func result(
    text: String = "hello there", turns: [Turn] = [], failedPieces: Int = 0
  ) -> MeetingTranscriptionJob.Result {
    MeetingTranscriptionJob.Result(
      composition: MeetingComposition(
        text: text, turns: turns, speakerNames: [:], echoTurnIDs: ["mic-3"], speakerCount: 1),
      speakerOutcomes: [.microphone: .single], forcedCuts: 0, failedPieces: failedPieces, failedRanges: [:],
      resumedPieces: 0, checkpointSaveFailures: 0, yieldCount: 0, processingSeconds: 1,
      audioSeconds: 1, resolved: placeholderResolved)
  }

  /// Replaced by `FakeJob` with the attempt it ran (`Result.resolving`).
  static let placeholderResolved = MeetingResolvedAttempt(
    attemptID: UUID(), requestedEngine: .parakeet, resolvedEngine: .parakeet,
    effectiveLanguage: nil, modelIdentity: nil, fallbackReason: nil)

  /// On a worker thread: once `gate`'s write is held, whether the main actor runs a job within
  /// 2 s. Releases the write either way.
  nonisolated static func mainActorAnswers(whileHolding gate: WriteGate) -> Bool {
    guard waitBlocking(gate.entered) == .success else { return false }
    let ran = DispatchSemaphore(value: 0)
    Task { @MainActor in ran.signal() }
    let answered = ran.wait(timeout: .now() + 2) == .success
    gate.release.signal()
    #expect(gate.timedOut.withLock { $0 } == false, "a held write waited out its bound")
    return answered
  }

  /// A bounded blocking wait, for a worker thread (never the main actor).
  nonisolated static func waitBlocking(_ semaphore: DispatchSemaphore) -> DispatchTimeoutResult {
    semaphore.wait(timeout: .now() + 10)
  }

  static func checkpoint(_ meetingID: UUID) -> MeetingProcessingCheckpoint {
    MeetingProcessingCheckpoint(
      key: .init(
        meetingID: meetingID, attemptID: UUID(), processingVersion: 3, pieceTargetSeconds: 60,
        pieceSearchSeconds: 15, seamPaddingSeconds: 1, cutsPieces: true, transcriptLanguage: nil,
        engine: .init(requested: .parakeet, resolved: .parakeet, modelIdentity: "ultra:rev"),
        microphoneCopy: .raw(nil), inputs: []),
      tracks: [:])
  }

  /// #4208: Transcribe again once the meeting offers it, and require that it was queued. A
  /// meeting reads `.ready` before its History row is published and its commit receipt is
  /// cleared, and Transcribe again is refused until then (`canTranscribeAgain`). A call made on
  /// `.ready` alone can be refused under load, and the test then waits for work that never
  /// starts.
  static func transcribeAgainOnceOffered(
    _ coordinator: MeetingCoordinator, meetingID: UUID, engine: MeetingEngineChoice = .parakeet,
    sourceLocation: SourceLocation = #_sourceLocation
  ) async {
    await eventually(
      "Transcribe again offered", { coordinator.canTranscribeAgain(meetingID) },
      sourceLocation: sourceLocation)
    let queued = await coordinator.transcribeAgain(meetingID: meetingID, engine: engine)
    #expect(queued, "Transcribe again was refused", sourceLocation: sourceLocation)
  }

  /// #4218: the live pass the test drove has ended. `.ready` is persisted before the pass
  /// publishes its History row, clears its commit receipt, settles the summary mark and clears
  /// its checkpoint; the coordinator releases `processing` only after those steps (on success
  /// or failure). So a test that reads any of those effects waits here, not on `.ready`.
  ///
  /// Pass completion is not publication success (a failed save keeps the receipt) and not
  /// summary completion (`startOwed` runs its own task). It is also not a launch wait: launch
  /// shows ready records and publishes their receipts without claiming `processing`. A retry
  /// passes the generation it replaced, so the old ready record cannot satisfy the wait.
  static func livePassFinished(
    _ coordinator: MeetingCoordinator, _ meetingID: UUID, replacing previous: UUID? = nil,
    timeout: Duration = .seconds(10), sourceLocation: SourceLocation = #_sourceLocation
  ) async {
    await eventually(
      "live pass finished", timeout: timeout,
      { livePassHasFinished(coordinator, meetingID, replacing: previous) },
      sourceLocation: sourceLocation)
  }

  static func livePassHasFinished(
    _ coordinator: MeetingCoordinator, _ meetingID: UUID, replacing previous: UUID? = nil
  ) -> Bool {
    guard let record = coordinator.record(id: meetingID), record.state == .ready else {
      return false
    }
    if let previous, record.committedTranscriptGeneration == previous { return false }
    return coordinator.processing?.meetingID != meetingID
  }

  /// Waits for `condition` through Observation, with a deadline that only fails the test.
  static func eventually(
    _ label: String, timeout: Duration = .seconds(10),
    drainFiles: Bool = true,
    _ condition: @escaping @MainActor () -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
  ) async {
    let waiter = Task { @MainActor in await MeetingWorkAdmission.waitUntil(condition) }
    let expired = ExpiryFlag()
    let deadline = Task { @MainActor in
      // deadline-fallback: ends a wait whose signal never came, and fails it below.
      guard (try? await Task.sleep(for: timeout)) != nil else { return }
      expired.value = true
      waiter.cancel()
    }
    await waiter.value
    deadline.cancel()
    // A condition Observation cannot see would only pass ON the deadline: that is a failure too.
    #expect(expired.value == false, "waited out the deadline: \(label)", sourceLocation: sourceLocation)
    #expect(condition(), "never satisfied: \(label)", sourceLocation: sourceLocation)
    // The live copy changes before its write lands: let queued meeting writes finish, so the
    // disk reads after this see them. Off while the test itself holds the writer queue.
    if drainFiles { await drainMeetingFiles() }
  }

  @MainActor
  final class ExpiryFlag {
    var value = false
  }

  static func drainMeetingFiles() async {
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      MeetingFileWriter.queue.async { done.resume() }
    }
  }

  private func onlyMeeting(_ harness: Harness) throws -> MeetingRecord {
    try #require(harness.coordinator.meetings.count == 1)
    return try #require(harness.coordinator.meetings.first)
  }

  /// #3147 PR4A (Codex integration r1 #1): a note typed while recording is stamped from the
  /// recorder's own host-time anchor, never the wall clock, so a slow start does not shift it.
  @Test("finished meetings save plain first and use the vocabulary frozen for each attempt")
  func frozenMeetingWords() async throws {
    let harness = try Harness()
    let text = "Sunny brought the notes."
    let turn = Turn(
      id: "m0-0", speakerId: "mic:you", startMs: 0, endMs: 1000,
      originalTextRange: 0..<text.utf16.count)
    harness.jobBehavior = { _ in Self.result(text: text, turns: [turn]) }
    harness.wordLookups = WordCorrector.buildLookups(
      words: [CustomWord(canonical: "Sunee", aliases: ["Sunny"])])
    let correctionGate = Gate()
    var corrections: [String] = []
    harness.afterPlainSave = { row, lookups in
      #expect(harness.saved.last?.meetingTranscriptGeneration == row.meetingTranscriptGeneration)
      #expect(row.text == text)
      #expect(row.processedText == nil)
      if let id = row.meetingID {
        #expect(FileManager.default.fileExists(atPath: harness.store.transcriptReplacementURL(for: id).path) == false)
      }
      await correctionGate.wait()
      corrections.append(WordCorrector().correct(row.text, using: lookups).corrected)
    }
    let coordinator = harness.coordinator
    coordinator.summaries = MeetingSummaryOwner(
      dependencies: .init(
        isEnabled: { true }, selection: { (.openAI, "test") }, cloudModelList: { nil },
        prepare: { _, _, _ in
          #expect(corrections.first == "Sunee brought the notes.")
          return .failure(.notReady)
        },
        visibleTranscript: { _ in nil },
        hasNoWords: { _ in false }, isLocalTurn: { _ in true }, wakes: nil,
        emitFinished: { _ in }, log: { _ in }),
      documents: coordinator.documents, lane: MeetingLocalModelLane())
    await coordinator.start(from: .history)
    let id = try onlyMeeting(harness).id
    harness.wordLookups = WordCorrector.buildLookups(
      words: [CustomWord(canonical: "Sunni", aliases: ["Sunny"])])
    await coordinator.stop(reason: .user)
    await Self.eventually("plain row published and correction admitted") { correctionGate.parked }
    #expect(coordinator.isWorkInFlight == false)
    #expect(coordinator.summaries?.activity[id] == nil)
    correctionGate.open()
    await Self.livePassFinished(coordinator, id)
    #expect(corrections == ["Sunee brought the notes."])
    await Self.eventually("summary starts after correction") {
      coordinator.summaries?.activity[id] != nil
    }
    let generation = try #require(coordinator.record(id: id)?.committedTranscriptGeneration)
    #expect(await coordinator.transcribeAgain(meetingID: id, engine: .parakeet))
    await Self.livePassFinished(coordinator, id, replacing: generation)
    #expect(corrections == ["Sunee brought the notes.", "Sunni brought the notes."])
  }

  /// #5652: when this fails, a meeting without a summary is never sent by its rule, an app update
  /// ends a send, or a deleted meeting is still written to while its folder goes.
  @Test("a first transcript with no summary to come goes out, and a deletion waits for the write")
  func firstTranscriptSendsTheNote() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    let app = FakeNotesApp()
    let gate = Gate()
    app.beforeWrite = { await gate.wait() }
    let place = NotePlace.obsidian(vaultPath: "/v", bookmark: nil, folder: "Acme")
    var setup = NoteAppsSetup()
    setup[.obsidian] = .init(isOn: true, parts: NoteParts(), meetings: place)
    coordinator.noteSender = MeetingNoteSender(
      dependencies: .init(
        destinations: [.obsidian: app], setup: { [setup] in setup },
        exists: { coordinator.record(id: $0)?.deletionRequested == false },
        source: { _ in
          MeetingNoteSource(title: "T", date: Date(timeIntervalSince1970: 0), summary: "S")
        },
        flushTyping: { _ in true },
        decide: { _, _, _ in .owed(.init(app: .obsidian, place: place, parts: NoteParts())) },
        records: coordinator.noteRecords, show: { _, _ in }, showApp: { _ in },
        watch: { _ in nil }, emit: { _ in }, log: { _ in }))
    await coordinator.start(from: .history)
    let id = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.livePassFinished(coordinator, id)
    await Self.eventually("write runs") { gate.parked }
    #expect(app.calls == ["create"])
    #expect(coordinator.isWorkInFlight)

    let deletion = Task { await coordinator.delete(meetingID: id) }
    await Self.eventually("deletion waits") {
      coordinator.noteSender?.lines(for: id).isEmpty == true
    }
    #expect(FileManager.default.fileExists(atPath: harness.store.folder(for: id).path))
    gate.open()
    #expect(await deletion.value)
    #expect(FileManager.default.fileExists(atPath: harness.store.folder(for: id).path) == false)
    #expect(coordinator.isWorkInFlight == false)
  }

  /// #5652: when this fails, a colleague counts as a client, or the user's own name proves that a
  /// client was in the call.
  @Test("after the launch every meeting is read; a call's names leave out the user")
  func whatTheSendRulesNeed() async throws {
    let harness = try Harness()
    func readyMeeting() throws -> UUID {
      var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
      try harness.store.create(record)
      record.state = .ready
      try harness.store.save(record)
      return record.id
    }
    let listed = try readyMeeting()
    let without = try readyMeeting()
    let damaged = try readyMeeting()
    try harness.store.saveCallSpeakers(
      CallSpeakerLog(
        surface: .meet, source: .rules, status: .observed, lag: nil, rules: nil,
        roster: CallSpeakerRoster(names: ["Dana Lee", "Me Myself"], selfNames: ["Me Myself"]),
        rosterFromParticipantList: true, observations: []), meeting: listed)
    try Data("{nope".utf8).write(to: harness.store.callSpeakersURL(for: damaged))

    let coordinator = harness.coordinator
    #expect(!coordinator.hasReadEveryMeeting)
    coordinator.launch()
    await Self.eventually("every meeting is read") { coordinator.hasReadEveryMeeting }
    for id in [listed, without, damaged] {
      #expect(coordinator.documents.loadState(id) == .loaded)
    }
    #expect(await coordinator.callNames(meetingID: listed) == ["Dana Lee"])
    #expect(await coordinator.callNames(meetingID: without) == [])
    #expect(await coordinator.callNames(meetingID: damaged) == nil)
  }

  @Test("the recording position counts from the recorder's anchor, only while recording")
  func recordingPositionFromTheRecorderAnchor() async throws {
    let harness = try Harness()
    let anchor: UInt64 = 1_000_000_000
    let elapsed = AudioConvertNanosToHostTime(2_500_000_000)
    var deps = harness.dependencies()
    deps.hostTime = { anchor + elapsed }
    let coordinator = MeetingCoordinator(dependencies: deps)
    await coordinator.start(from: .menu)
    let meetingID = try #require(coordinator.meetings.first?.id)
    let recorder = try #require(harness.recorders.first)
    recorder.anchor = anchor
    let position = try #require(coordinator.recordingPositionMs(meetingID: meetingID))
    #expect(abs(position - 2_500) <= 1)
    #expect(coordinator.recordingPositionMs(meetingID: UUID()) == nil, "another meeting")
    recorder.anchor = anchor + elapsed + 10
    #expect(coordinator.recordingPositionMs(meetingID: meetingID) == 0, "a clock before the anchor")
    await coordinator.stop(reason: .user)
    #expect(coordinator.recordingPositionMs(meetingID: meetingID) == nil, "not after Stop")
  }

  /// #4578: a meeting whose transcript is due when no speech engine is on the Mac. When this
  /// fails, a pass loads (and downloads) a removed engine, or the meeting sits Transcribing
  /// forever instead of saying why and keeping its audio for Transcribe again.
  @Test("with no speech engine the meeting fails with the reason, runs no pass and keeps its audio")
  func noEngineFailsWithTheReason() async throws {
    let harness = try Harness()
    harness.resolveEngine = { _ in nil }
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("failed") {
      coordinator.record(id: meetingID)?.state == .failed && coordinator.processing == nil
    }
    let saved = try harness.store.load(id: meetingID)
    #expect(saved.failureCode == "no_engine_downloaded")
    #expect(harness.jobs.isEmpty, "no pass was built")
    #expect(harness.ended.count == 1)
    #expect(
      MeetingsPresentation.failureLine(saved)
        == "No speech engine was downloaded. Download one in Settings, then use Transcribe again.")
    #expect(FileManager.default.fileExists(atPath: harness.store.folder(for: meetingID).path))
  }

  /// #4578: a meeting whose engine was removed is written by the other downloaded engine, and
  /// History says which one, in both directions. When this fails, the meeting loses its
  /// transcript although an engine is downloaded, or History names the wrong engine.
  @Test(
    "a removed engine's meeting is written by the other one, stamped and published",
    arguments: [MeetingEngineChoice.parakeet, .whisper])
  func removedEngineFallsBackThroughPublication(requested: MeetingEngineChoice) async throws {
    let harness = try Harness()
    harness.transcriptEngine = requested
    // The real resolver with only the other engine downloaded.
    harness.resolveEngine = { attempt in
      await MeetingWiring.resolve(
        attempt, whisper: MeetingWiringTests.whisperEngine(path: requested == .parakeet ? "/m.gguf" : nil),
        parakeetInstalled: { requested == .whisper })
    }
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.livePassFinished(coordinator, meetingID)
    let other: MeetingEngineChoice = requested == .parakeet ? .whisper : .parakeet
    let saved = try harness.store.load(id: meetingID)
    #expect(saved.requestedTranscriptEngine == requested)
    #expect(saved.transcriptEngineUsed == other)
    #expect(saved.transcriptEngineFallbackReason == .notDownloaded)
    #expect(harness.saved.count == 1, "the transcript reached History")
    #expect(harness.jobs.first?.receivedAttempts.first?.requestedEngine == requested)
  }

  /// #4578: Transcribe again with no engine keeps the transcript it would have replaced, and a
  /// later Transcribe again (once an engine is back) runs on it. When this fails, a retry with
  /// nothing downloaded erases the meeting's transcript.
  @Test("Transcribe again with no engine keeps the old transcript; with one back it runs")
  func noEngineRetryKeepsTheTranscript() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.livePassFinished(coordinator, meetingID)
    let committed = try #require(coordinator.record(id: meetingID)?.committedTranscriptGeneration)
    let transcriptID = try harness.store.load(id: meetingID).transcriptID

    harness.resolveEngine = { _ in nil }
    await Self.transcribeAgainOnceOffered(coordinator, meetingID: meetingID)
    await Self.eventually("failed") {
      coordinator.record(id: meetingID)?.state == .failed && coordinator.processing == nil
    }
    let failed = try harness.store.load(id: meetingID)
    #expect(failed.failureCode == "no_engine_downloaded")
    #expect(failed.committedTranscriptGeneration == committed, "the old transcript stays")
    #expect(failed.transcriptID == transcriptID)
    #expect(harness.removedRows.isEmpty && harness.saved.count == 1)
    #expect(harness.jobs.count == 1, "no pass was built for the refused retry")

    // Whisper is downloaded now; Parakeet is still gone.
    harness.resolveEngine = { attempt in
      await MeetingWiring.resolve(
        attempt, whisper: MeetingWiringTests.whisperEngine(path: "/m.gguf"),
        parakeetInstalled: { false })
    }
    await Self.transcribeAgainOnceOffered(coordinator, meetingID: meetingID)
    await Self.livePassFinished(coordinator, meetingID, replacing: committed)
    let rewritten = try harness.store.load(id: meetingID)
    #expect(rewritten.transcriptEngineUsed == .whisper)
    #expect(rewritten.transcriptEngineFallbackReason == .notDownloaded)
    #expect(rewritten.failureCode == nil)
  }

  // MARK: - #5414: a pass whose engine stopped early

  /// A result in which the engine stopped early in `stopped` pieces and kept their words.
  static func stoppedResult(text: String, stopped: Int) -> MeetingTranscriptionJob.Result {
    var result = result(text: text)
    result.stoppedEarlyPieces = stopped
    return result
  }

  /// When this fails, Transcribe again replaces a whole transcript with one that stops early.
  /// Control: the same retry with nothing stopped replaces it.
  @Test("Transcribe again that stopped early keeps the earlier transcript; a whole one replaces it")
  func stoppedEarlyRetryKeepsTheTranscript() async throws {
    let harness = try Harness()
    harness.jobBehavior = { _ in Self.stoppedResult(text: "the first one", stopped: 0) }
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.livePassFinished(coordinator, meetingID)
    let first = try harness.store.load(id: meetingID)
    let committed = try #require(first.committedTranscriptGeneration)

    harness.resolveEngine = { attempt in
      await MeetingWiring.resolve(
        attempt, whisper: nil,
        cohere: MeetingWiringTests.cohereEngine(installed: [.cohereLarge]),
        parakeetInstalled: { true })
    }
    harness.jobBehavior = { access in
      try await #require(access).save(Self.checkpoint(try #require(access).meetingID))
      return Self.stoppedResult(text: "cut short", stopped: 2)
    }
    await Self.transcribeAgainOnceOffered(coordinator, meetingID: meetingID, engine: .cohereLarge)
    await Self.eventually("failed") {
      coordinator.record(id: meetingID)?.state == .failed && coordinator.processing == nil
    }
    let kept = try harness.store.load(id: meetingID)
    #expect(kept.failureCode == "pass_failed")
    #expect(kept.committedTranscriptGeneration == committed)
    #expect(kept.transcriptID == first.transcriptID)
    #expect(kept.transcriptEngineUsed == first.transcriptEngineUsed)
    #expect(kept.transcriptEngineFallbackReason == first.transcriptEngineFallbackReason)
    #expect(harness.saved.map(\.text) == ["the first one"], "History was not written")
    #expect(harness.removedRows.isEmpty)
    guard case .none = harness.store.loadTranscriptReplacement(meeting: meetingID) else {
      Issue.record("a replacement was left to publish")
      return
    }
    #expect(
      FileManager.default.fileExists(atPath: harness.checkpointURL(meetingID).path),
      "the attempt's progress stays, as after any failed pass")
    #expect(harness.ended.count == 2)
    #expect(harness.ended.last?.stoppedEarlyPieces == 2)

    harness.jobBehavior = { _ in Self.stoppedResult(text: "the whole one", stopped: 0) }
    await Self.transcribeAgainOnceOffered(coordinator, meetingID: meetingID, engine: .cohereLarge)
    await Self.livePassFinished(coordinator, meetingID, replacing: committed)
    let replaced = try harness.store.load(id: meetingID)
    #expect(replaced.transcriptEngineUsed == .cohereLarge)
    #expect(replaced.failureCode == nil)
    #expect(harness.saved.map(\.text) == ["the first one", "the whole one"])
  }

  /// When this fails, a first meeting the engine stopped early in shows no transcript at all.
  @Test("a first transcript that stopped early is shown: there is nothing better to keep")
  func stoppedEarlyFirstPassCommits() async throws {
    let harness = try Harness()
    harness.jobBehavior = { _ in Self.stoppedResult(text: "most of it", stopped: 1) }
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.livePassFinished(coordinator, meetingID)
    #expect(harness.saved.map(\.text) == ["most of it"])
    #expect(try harness.store.load(id: meetingID).failureCode == nil)
  }

  /// When this fails, an older build resumes a meeting that already names a Cohere model and
  /// reads around it. Control: a meeting that stays on Parakeet keeps the format older builds
  /// read.
  @Test(
    "a Parakeet meeting moved to Cohere says so on disk before its pass starts",
    arguments: [(parakeet: true, format: 5), (parakeet: false, format: 6)])
  func resolvedEngineIsOnDiskBeforeThePass(row: (parakeet: Bool, format: Int)) async throws {
    let harness = try Harness()
    harness.resolveEngine = { attempt in
      await MeetingWiring.resolve(
        attempt, whisper: nil,
        cohere: MeetingWiringTests.cohereEngine(installed: [.cohereLarge]),
        parakeetInstalled: { row.parakeet })
    }
    var formatAtStart: Int?
    harness.jobBehavior = { [store = harness.store] access in
      let url = store.folder(for: try #require(access).meetingID)
        .appendingPathComponent("meeting.json")
      let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
      formatAtStart = json?["formatVersion"] as? Int
      return Self.result()
    }
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.livePassFinished(coordinator, meetingID)
    #expect(formatAtStart == row.format)
    #expect(
      try harness.store.load(id: meetingID).transcriptEngineUsed
        == (row.parakeet ? .parakeet : .cohereLarge))
  }

  @Test("the bounded wait fails when its signal never comes")
  func eventuallyFailsOnDeadline() async {
    await withKnownIssue {
      await Self.eventually("never", timeout: .milliseconds(50)) { false }
    }
  }

  /// #4218 control: `.ready` is observable while the History save is parked, and the live-pass
  /// wait does not accept it until the pass releases its claim.
  @Test("the live-pass wait holds while the History save after ready is parked")
  func livePassWaitHoldsDuringPublication() async throws {
    let harness = try Harness()
    let saving = Gate()
    // Releases the parked save on every exit; the suite's time limit would not resume it.
    defer { saving.open() }
    harness.saveGate = saving
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("save in flight") { saving.parked }
    #expect(coordinator.record(id: meetingID)?.state == .ready)
    #expect(coordinator.processing?.meetingID == meetingID)
    #expect(harness.saved.isEmpty)
    // The wait itself, not only its predicate, stays blocked while the save is parked: it
    // runs to its deadline (the expected known issues), exactly as `eventuallyFailsOnDeadline`.
    await withKnownIssue {
      await Self.livePassFinished(coordinator, meetingID, timeout: .milliseconds(50))
    }
    #expect(saving.parked, "still parked: the deadline above expired during publication")
    saving.open()
    await Self.livePassFinished(coordinator, meetingID)
    #expect(harness.saved.count == 1)
    // A retry names the generation it replaces; that ready record never satisfies its wait.
    let generation = try #require(coordinator.record(id: meetingID)?.committedTranscriptGeneration)
    #expect(Self.livePassHasFinished(coordinator, meetingID, replacing: generation) == false)
  }

  // MARK: - Start, stop and commit

  @Test("start then stop records once, then saves History, then ready, then clears progress")
  func recordStopCommitInOrder() async throws {
    let harness = try Harness()
    harness.jobBehavior = { access in
      // Progress saved mid-pass, as the real job does.
      try await #require(access).save(Self.checkpoint(try #require(access).meetingID))
      return Self.result()
    }
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    await coordinator.start(from: .history)
    #expect(harness.recorders.count == 1)
    #expect(coordinator.isRecording)
    #expect(coordinator.boundMicrophoneUID == "fake-mic")
    #expect(harness.activitiesBegun == 1)
    let meetingID = try onlyMeeting(harness).id

    await coordinator.stop(reason: .user)
    await Self.livePassFinished(coordinator, meetingID)

    #expect(harness.recorders.first?.stopCalls == 1)
    #expect(harness.activitiesEnded == 1)
    #expect(harness.jobs.count == 1)
    #expect(harness.jobs.first?.receivedTracks[.microphone]?.isEmpty == false)
    // #3973 C2: the receipt, then ready, then History: the row is written once committed.
    #expect(harness.stateAtSave == [.ready])
    let row = try #require(harness.saved.first)
    let record = try harness.store.load(id: meetingID)
    #expect(row.id == record.transcriptID)
    #expect(row.meetingID == meetingID)
    #expect(row.text == "hello there")
    #expect(record.echoTurnIDs == ["mic-3"])
    #expect(record.speakerOutcomes == [.microphone: .single])
    #expect(record.segments[.microphone]?.first?.frameCount == 16_000)
    #expect(FileManager.default.fileExists(atPath: harness.checkpointURL(meetingID).path) == false)
    #expect(coordinator.isWorkInFlight == false)
  }

  #if DEBUG
    @Test(
      "a failed Stop save keeps audio and never leaves the live meeting recording",
      .bug("https://github.com/saurabhav88/EnviousWispr/issues/4267", "Stop save failure"))
    func stopSaveFailureDoesNotLeaveMeetingRecording() async throws {
      for failedSaves in [2, 0] {
        let harness = try Harness()
        let coordinator = harness.coordinator
        await coordinator.start(from: .history)
        let meetingID = try onlyMeeting(harness).id
        // Keep the successful Stop queued instead of letting its final pass claim it.
        harness.freeBytes = 0
        harness.writeGate.failNext(failedSaves)

        await coordinator.stop(reason: .user)

        let record = try #require(coordinator.liveRecordForTesting(meetingID))
        #expect(record.state != .recording)
        #expect(record.audioKept == true)
        #expect(coordinator.phase == .idle)
        #expect(harness.logs.filter { $0.hasPrefix("meeting save failed") }.count == failedSaves)
        if failedSaves == 2 {
          #expect(record.state == .interrupted)
          #expect(record.wasInterrupted == true)
          #expect(coordinator.isCloseOwned(meetingID))
          #expect(coordinator.notice == .storageFailed)
          // Neither failed write became durable; launch recovery still sees the old record.
          let durable = try harness.store.load(id: meetingID)
          #expect(durable.state == .recording)
          #expect(durable.audioKept == true)
        } else {
          #expect(record.state == .queued)
          #expect(try harness.store.load(id: meetingID).state == .queued)
          #expect(coordinator.isCloseOwned(meetingID) == false)
        }
      }
    }

    @Test(
      "a Stop save retry keeps a rename queued during the failed save",
      .bug("https://github.com/saurabhav88/EnviousWispr/issues/4267", "Stop retry keeps rename"))
    func stopSaveRetryKeepsRenameMadeDuringFailedSave() async throws {
      let harness = try Harness()
      let coordinator = harness.coordinator
      await coordinator.start(from: .history)
      let meetingID = try onlyMeeting(harness).id
      harness.freeBytes = 0
      let gate = harness.writeGate
      gate.arm()
      gate.failNext(1)
      defer { gate.release.signal() }

      let stopping = Task { await coordinator.stop(reason: .user) }
      // The semaphore must wait off the main actor so Stop and rename can enter while held.
      try #require(
        await Task.detached { Self.waitBlocking(gate.entered) }.value == .success,
        "the first Stop save never started")
      let renaming = Task { await coordinator.rename(meetingID: meetingID, title: "Board sync") }
      await Self.eventually("rename pending during Stop save", drainFiles: false) {
        coordinator.liveRecordForTesting(meetingID)?.title == "Board sync"
      }
      gate.release.signal()
      await stopping.value
      await renaming.value

      let durable = try harness.store.load(id: meetingID)
      let live = try #require(coordinator.liveRecordForTesting(meetingID))
      #expect(durable.title == "Board sync")
      #expect(live.title == "Board sync")
      #expect(durable.state != .recording)
      #expect(live.state != .recording)
      #expect(harness.logs.filter { $0.hasPrefix("meeting save failed") }.count == 1)
      #expect(gate.timedOut.withLock { $0 } == false, "a held write waited out its bound")
    }
  #endif

  /// #3973 C2 (plan §3 item 5): the History row is written after the ready barrier. A write
  /// that fails there leaves the transcript committed and its receipt kept (storage failure
  /// shown, Transcribe again waiting), and the next launch publishes exactly that row.
  @Test("a History save that fails after the ready barrier is published by the next launch")
  func failedHistorySavePublishesAtNextLaunch() async throws {
    let harness = try Harness()
    harness.saveError = CocoaError(.fileWriteOutOfSpace)
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    // #4218: the pass ends with its publication failed; completion is not publication.
    await Self.livePassFinished(coordinator, meetingID)
    #expect(harness.saved.isEmpty)
    #expect(coordinator.notice == .storageFailed)
    #expect(!coordinator.canTranscribeAgain(meetingID), "the receipt is settled first")
    guard case .receipt(let receipt) = harness.store.loadTranscriptReplacement(meeting: meetingID)
    else {
      Issue.record("no receipt kept")
      return
    }
    let record = try harness.store.load(id: meetingID)
    #expect(record.committedTranscriptGeneration == receipt.candidate.generation)
    #expect(receipt.previous == nil, "a first transcript")

    let relaunched = try Harness(copying: harness.root)
    relaunched.coordinator.launch()
    await Self.eventually("published") { relaunched.saved.count == 1 }
    let row = try #require(relaunched.saved.first)
    #expect(row.id == record.transcriptID)
    #expect(row.meetingTranscriptAttemptID == receipt.candidate.generation)
    await Self.eventually("offered again") { relaunched.coordinator.canTranscribeAgain(meetingID) }
    guard case .none = relaunched.store.loadTranscriptReplacement(meeting: meetingID) else {
      Issue.record("the receipt was not cleared")
      return
    }
  }

  /// #4069: "Turn off dictation during meetings" follows the real coordinator's capture phase:
  /// starting, recording and stopping refuse a dictation start; idle and no coordinator pass.
  @Test("dictation is refused through starting, recording and stopping, and only with the switch on")
  func dictationRefusalFollowsTheCapturePhase() async throws {
    let box = MeetingCoordinatorBox()
    #expect(box.refusesDictation(turnedOff: true) == false, "no coordinator, no meeting")

    // Starting: a recorder that parks in start.
    let held = try Harness()
    held.recorderStart = .hold
    box.coordinator = held.coordinator
    #expect(box.refusesDictation(turnedOff: true) == false, "idle")
    let starting = Task { await held.coordinator.start(from: .menu) }
    await Self.eventually("start parked") { held.recorders.first?.startParked == true }
    #expect(held.coordinator.phase == .starting)
    #expect(box.refusesDictation(turnedOff: true))
    #expect(box.refusesDictation(turnedOff: false) == false, "the switch is off")
    await held.coordinator.stop(reason: .user)
    await starting.value
    #expect(box.refusesDictation(turnedOff: true) == false, "idle after a Stop during start")

    // Recording, then stopping while the files close.
    let harness = try Harness()
    let coordinator = harness.coordinator
    box.coordinator = coordinator
    await coordinator.start(from: .history)
    guard case .recording = coordinator.phase else {
      Issue.record("expected recording, got \(coordinator.phase)")
      return
    }
    #expect(box.refusesDictation(turnedOff: true))
    let closing = Gate()
    try #require(harness.recorders.first).stopGate = closing
    let stopping = Task { await coordinator.stop(reason: .user) }
    await Self.eventually("stopping") { closing.parked }
    guard case .stopping = coordinator.phase else {
      Issue.record("expected stopping, got \(coordinator.phase)")
      return
    }
    #expect(box.refusesDictation(turnedOff: true))
    closing.open()
    await stopping.value
    #expect(coordinator.phase == .idle)
    #expect(box.refusesDictation(turnedOff: true) == false, "idle again after Stop")
  }

  @Test("a Stop while the recorder is still starting reaches that recorder")
  func stopDuringStartReachesRecorder() async throws {
    let harness = try Harness()
    harness.recorderStart = .hold
    let coordinator = harness.coordinator
    let starting = Task { await coordinator.start(from: .menu) }
    await Self.eventually("start parked") { harness.recorders.first?.startParked == true }
    #expect(coordinator.phase == .starting)

    await coordinator.stop(reason: .user)
    await starting.value

    #expect(harness.recorders.count == 1)
    #expect(harness.recorders.first?.stopCalls == 1)
    #expect(coordinator.phase == .idle)
    // Never began: nothing to end.
    #expect(harness.activitiesBegun == 0)
    #expect(harness.activitiesEnded == 0)
    let meetingID = try onlyMeeting(harness).id
    // The audio it wrote while starting is processed, not lost.
    await Self.eventually("ready") { coordinator.record(id: meetingID)?.state == .ready }
  }

  @Test("a microphone that cannot start refuses Start and leaves no meeting")
  func microphoneUnavailableRefuses() async throws {
    let harness = try Harness()
    harness.recorderStart = .failEmpty
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    #expect(coordinator.phase == .idle)
    #expect(coordinator.notice == .microphoneUnavailable)
    #expect(coordinator.meetings.isEmpty)
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: harness.root.path)
        .filter { !$0.hasPrefix(".") }.isEmpty)
    #expect(harness.activitiesBegun == harness.activitiesEnded)
    #expect(harness.jobs.isEmpty)
  }

  /// #4601: a meeting start whose microphone did not answer shows the stuck-microphone notice,
  /// not the generic "could not start" one, and leaves no meeting.
  @Test("a microphone that did not answer shows its own notice and leaves no meeting")
  func microphoneNotRespondingNotice() async throws {
    let harness = try Harness()
    harness.recorderStart = .failNotResponding
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    #expect(coordinator.phase == .idle)
    #expect(coordinator.notice == .microphoneNotResponding)
    #expect(coordinator.meetings.isEmpty)
  }

  @Test("a microphone lost during the start keeps what reached disk and processes it")
  func microphoneLostKeepsAudio() async throws {
    let harness = try Harness()
    harness.recorderStart = .fail
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    #expect(coordinator.phase == .idle)
    #expect(coordinator.notice == .microphoneUnavailable)
    let meetingID = try #require(harness.recorders.first).configuration.meetingID
    await Self.livePassFinished(coordinator, meetingID)
    let record = try harness.store.load(id: meetingID)
    #expect(record.wasInterrupted == true)
    #expect(record.trackStatus[.microphone] == .failed)
    #expect(harness.saved.count == 1)
    #expect(harness.activitiesBegun == harness.activitiesEnded)
  }

  @Test("a calendar name is on the meeting from its first write and survives a reload")
  func calendarTitleNamesTheMeeting() async throws {
    let harness = try Harness()
    harness.calendar = Self.calendarEvent("Customer sync: Acme")
    let coordinator = harness.coordinator
    await coordinator.start(from: .menu)
    let meeting = try onlyMeeting(harness)
    #expect(meeting.title == "Customer sync: Acme")
    // The lookup and the record use one start time.
    #expect(harness.calendarLookups == [meeting.createdAt])
    #expect(try harness.store.load(id: meeting.id).title == "Customer sync: Acme")
    await coordinator.stop(reason: .user)
  }

  /// #4286: a calendar event with these invitees (Dana organizes) for the Start lookup to return.
  static func calendarEvent(_ title: String, invitees: [String] = ["Dana Lee", "Li Wu"])
    -> CalendarEventSnapshot
  {
    CalendarEventSnapshot(
      title: title, start: Date(timeIntervalSinceReferenceDate: 815_000_000),
      end: Date(timeIntervalSinceReferenceDate: 815_002_700),
      attendees: invitees.enumerated().map { index, name in
        AttendeeFact(
          name: name, email: name.lowercased().replacingOccurrences(of: " ", with: ".") + "@acme.com",
          role: .required, status: .accepted, isSelf: false, isOrganizer: index == 0)
      }, rivalEvents: 0, isCanceled: false)
  }

  @Test("the matched event's facts are saved once the Start commits, stamped with its start time")
  func calendarFactsSavedAfterCommit() async throws {
    let harness = try Harness()
    harness.calendar = Self.calendarEvent("Acme renewal")
    let coordinator = harness.coordinator
    await coordinator.start(from: .menu)
    let meeting = try onlyMeeting(harness)
    await Self.eventually("facts saved") {
      coordinator.documents.context(meeting.id)?.attendees.count == 2
    }
    guard case .loaded(let saved) = harness.store.loadContext(meeting: meeting.id) else {
      Issue.record("context.json was not saved")
      return
    }
    #expect(saved.calendarEvents.map(\.title) == ["Acme renewal"])
    #expect(saved.attendees.map(\.name) == ["Dana Lee", "Li Wu"])
    #expect(saved.facts.allSatisfy { $0.capturedAt == meeting.createdAt && $0.source == "calendar.eventkit" })
    await coordinator.stop(reason: .user)
    #expect(harness.store.loadContext(meeting: meeting.id) == .loaded(saved), "a Stop keeps them")
  }

  @Test("no matched event saves no facts")
  func noCalendarNoFacts() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .menu)
    let meeting = try onlyMeeting(harness)
    await coordinator.stop(reason: .user)
    // Idle alone is not an end: right after Stop there is a gap before the final pass claims
    // its unit, and `isWorkInFlight` reads false in it (#4390). Wait for the pass to end first.
    await Self.livePassFinished(coordinator, meeting.id)
    await Self.eventually("idle") { !coordinator.isWorkInFlight }
    #expect(harness.store.loadContext(meeting: meeting.id) == .absent)
    #expect(coordinator.documents.context(meeting.id) == nil)
  }

  @Test("each meeting keeps its own event's facts across a Stop and a newer Start")
  func factsStayWithTheirMeeting() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    harness.calendar = Self.calendarEvent("First", invitees: ["Ana"])
    await coordinator.start(from: .menu)
    let first = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    harness.calendar = Self.calendarEvent("Second", invitees: ["Bo"])
    await coordinator.start(from: .menu)
    let second = try #require(coordinator.meetings.map(\.id).first { $0 != first })
    await Self.eventually("both saved") {
      coordinator.documents.context(first)?.attendees.count == 1
        && coordinator.documents.context(second)?.attendees.count == 1
    }
    #expect(coordinator.documents.context(first)?.attendees.map(\.name) == ["Ana"])
    #expect(coordinator.documents.context(second)?.attendees.map(\.name) == ["Bo"])
    await coordinator.stop(reason: .user)
  }

  @Test("deleting a meeting whose facts are being saved leaves no facts and no folder")
  func deleteDuringFactsSave() async throws {
    let harness = try Harness()
    harness.calendar = Self.calendarEvent("Acme renewal")
    let coordinator = harness.coordinator
    await coordinator.start(from: .menu)
    let meetingID = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await coordinator.delete(meetingID: meetingID)
    await Self.eventually("nothing pending") {
      !coordinator.documents.hasPendingWork && coordinator.queuedFileOperations == 0
    }
    #expect(coordinator.documents.context(meetingID) == nil)
    #expect(coordinator.documents.entries[meetingID] == nil)
    #expect(FileManager.default.fileExists(atPath: harness.store.folder(for: meetingID).path) == false)
  }

  @Test("no calendar name leaves the title empty for the date name")
  func noCalendarTitle() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .menu)
    #expect(try onlyMeeting(harness).title == nil)
    await coordinator.stop(reason: .user)
  }

  @Test("a Stop during the calendar lookup creates nothing, and its late name is dropped")
  func stopDuringCalendarLookup() async throws {
    let harness = try Harness()
    harness.calendar = Self.calendarEvent("Late name")
    let gate = Gate()
    harness.calendarGate = gate
    let coordinator = harness.coordinator
    let starting = Task { await coordinator.start(from: .menu) }
    await Self.eventually("lookup parked") { gate.parked }
    await coordinator.stop(reason: .user)
    gate.open()
    let outcome = await starting.value
    #expect(outcome == .superseded(meetingID: nil))
    #expect(coordinator.meetings.isEmpty)
    #expect(harness.recorders.isEmpty)
    #expect(coordinator.phase == .idle)
    #expect(coordinator.documents.entries.isEmpty, "no facts for a Start that never committed")
  }

  @Test("Start is refused before any source opens: low disk, or sound that did not settle")
  func startRefusals() async throws {
    let harness = try Harness()
    harness.freeBytes = 10_000_000
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    #expect(coordinator.notice == .lowDisk)
    #expect(harness.settleCalls == 0)

    harness.freeBytes = 50_000_000_000
    harness.settles = false
    await coordinator.start(from: .history)
    #expect(coordinator.notice == .finishDictationFirst)
    #expect(harness.settleCalls == 1)
    #expect(harness.recorders.isEmpty)
    #expect(coordinator.meetings.isEmpty)
    #expect(coordinator.phase == .idle)

    // A later attempt that settles starts normally.
    harness.settles = true
    await coordinator.start(from: .history)
    #expect(coordinator.isRecording)
    #expect(harness.recorders.count == 1)
    await coordinator.stop(reason: .user)
  }

  @Test("a file whose close timed out is never read now; launch recovery takes it")
  func timedOutCloseIsNotProcessed() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    try #require(harness.recorders.first).report = MeetingRecorder.StopReport(
      microphone: .timedOut, callSound: nil)
    await coordinator.stop(reason: .user)

    let record = try harness.store.load(id: meetingID)
    #expect(record.state == .interrupted)
    #expect(record.wasInterrupted == true)
    #expect(record.trackStatus[.microphone] == .failed)
    #expect(harness.jobs.isEmpty)
    // Nor does playback (#3972 C5c).
    #expect(coordinator.playbackSource(meetingID: meetingID) == nil)

    // This session never touches files the queued close still owns.
    await coordinator.transcribeAgain(meetingID: meetingID, engine: .parakeet)
    await coordinator.deleteAudio(meetingID: meetingID)
    await coordinator.delete(meetingID: meetingID)
    #expect(harness.jobs.isEmpty)
    #expect(try harness.store.segmentFiles(meeting: meetingID).isEmpty == false)
    #expect(harness.removedRows.isEmpty)
    #expect(try harness.store.load(id: meetingID).deletionRequested)

    // Next launch: the marked deletion completes; the files are no longer owned.
    let relaunched = MeetingCoordinator(dependencies: harness.dependencies())
    relaunched.launch()
    await Self.eventually("deleted after launch") {
      harness.removedRows.contains(record.transcriptID)
    }
    #expect(harness.removedRows == [record.transcriptID])
  }

  @Test("a timed-out close left for launch is recovered and processed")
  func timedOutCloseRecoversAtLaunch() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    try #require(harness.recorders.first).report = MeetingRecorder.StopReport(
      microphone: .timedOut, callSound: nil)
    await coordinator.stop(reason: .user)
    #expect(harness.jobs.isEmpty)

    // Next launch: recovered from the files on disk and processed.
    let relaunched = MeetingCoordinator(dependencies: harness.dependencies())
    relaunched.launch()
    await Self.livePassFinished(relaunched, meetingID)
    #expect(harness.saved.count == 1)
  }

  /// #4105: when this fails, a live words download can start while a meeting records or its
  /// transcript is being made, or stays refused after it is ready.
  @Test("a meeting counts as active from Start until its final pass ends")
  func meetingActivityForDownloads() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    let hold = Gate()
    harness.jobBehavior = { _ in
      await hold.wait()
      return Self.result()
    }
    #expect(coordinator.isMeetingActive == false)
    guard case .recording(let meetingID) = await coordinator.start(from: .history) else {
      Issue.record("the meeting did not start")
      return
    }
    #expect(coordinator.isMeetingActive, "recording")
    await coordinator.stop(reason: .user)
    await Self.eventually("processing") { hold.parked }
    #expect(coordinator.isMeetingActive, "its final pass runs")
    hold.open()
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && !coordinator.hasFinalPassWork
    }
    #expect(coordinator.isMeetingActive == false)
  }

  // MARK: - Transcript language (#4105)

  /// #4105 (plan R1.7): when these fail, a meeting is transcribed in a language other than the
  /// one Settings held when it started: after a crash, while it waited in the queue, or on
  /// Transcribe again.
  @Test("the Start language is in the first saved record, and a crash before the next save keeps it")
  func startLanguageSurvivesACrashBeforeThePostCaptureSave() async throws {
    let harness = try Harness()
    harness.language = .locked("de")
    harness.recorderStart = .hold
    let coordinator = harness.coordinator
    let starting = Task { await coordinator.start(from: .history) }
    // Capture is parked: the record on disk is the one Start created, before any later save.
    await Self.eventually("capture started") { harness.recorders.count == 1 }
    harness.language = .locked("fr")
    let meetingID = try onlyMeeting(harness).id
    let created = try harness.store.load(id: meetingID)
    #expect(created.state == .recording)
    #expect(created.transcriptLanguage == "de")

    // A crash now: the next launch recovers that record and transcribes it in German, whatever
    // Settings holds.
    let relaunched = try Harness(copying: harness.root)
    relaunched.language = .locked("fr")
    relaunched.coordinator.launch()
    await Self.eventually("ready after launch") {
      relaunched.coordinator.record(id: meetingID)?.state == .ready
    }
    #expect(relaunched.jobs.flatMap(\.receivedLanguages) == ["de"])

    await coordinator.stop(reason: .user)
    _ = await starting.value
  }

  /// #4105, #3973 C2 (plan G2): a queued pass runs the attempt its Start froze, whatever
  /// Settings say by then; Transcribe again is a new attempt that freezes the meeting language
  /// chosen when it is pressed, and a later Settings change never reaches it.
  @Test("a queued meeting uses its Start language; Transcribe again freezes the language chosen then")
  func queuedAndRetriedPassesUseTheStartLanguage() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    let hold = Gate()
    harness.jobBehavior = { _ in
      await hold.wait()
      return Self.result()
    }
    // Meeting A (Auto) is processing and held; meeting B (German) waits in the queue.
    await coordinator.start(from: .history)
    await coordinator.stop(reason: .user)
    await Self.eventually("A processing") { hold.parked }
    harness.language = .locked("de")
    guard case .recording(let meetingB) = await coordinator.start(from: .history) else {
      Issue.record("meeting B did not start")
      hold.open()
      return
    }
    await coordinator.stop(reason: .user)
    #expect(coordinator.record(id: meetingB)?.state == .queued)
    harness.language = .locked("fr")
    hold.open()
    await Self.eventually("both ready") {
      coordinator.record(id: meetingB)?.state == .ready && coordinator.processing == nil
    }
    #expect(harness.jobs.map(\.receivedLanguages) == [[nil], ["de"]])

    let started = try #require(harness.jobs.last?.receivedAttempts.first)

    // Transcribe again after Settings moved on: a new attempt in the language chosen now
    // (Spanish), held while Settings move again (French), which never reaches it.
    harness.language = .locked("es")
    let rerun = Gate()
    harness.jobBehavior = { _ in
      await rerun.wait()
      return Self.result()
    }
    let previous = coordinator.record(id: meetingB)?.committedTranscriptGeneration
    #expect(await coordinator.transcribeAgain(meetingID: meetingB, engine: .parakeet))
    await Self.eventually("rerun processing") { rerun.parked }
    harness.language = .locked("fr")
    rerun.open()
    await Self.livePassFinished(coordinator, meetingB, replacing: previous)
    #expect(harness.jobs.last?.receivedLanguages == ["es"])
    let again = try #require(harness.jobs.last?.receivedAttempts.first)
    #expect(again.attemptID != started.attemptID, "Transcribe again is a new attempt")
    #expect(again.languageIntent == "es")
    #expect(coordinator.record(id: meetingB)?.committedTranscriptAttemptID == again.attemptID)
    #expect(coordinator.record(id: meetingB)?.pendingAttempt == nil)
  }

  @Test("a failed close marks the track failed but keeps its audio for processing")
  func failedCloseStillProcesses() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    try #require(harness.recorders.first).report = MeetingRecorder.StopReport(
      microphone: .failed, callSound: nil)
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") { coordinator.record(id: meetingID)?.state == .ready }
    #expect(try harness.store.load(id: meetingID).trackStatus[.microphone] == .failed)
  }

  @Test("#4355: the echo provenance the recorder froze at Start is saved with the meeting; none without call sound")
  func startSavesEchoProvenance() async throws {
    for callSound in [MeetingTrackStatus.captured, .off] {
      let harness = try Harness()
      harness.callSound = callSound == .captured
      harness.recorderStart = .succeed(callSound: callSound)
      let coordinator = harness.coordinator
      let outcome = await coordinator.start(from: .history)
      guard case .recording(let meetingID) = outcome else {
        Issue.record("the Start did not record: \(outcome)")
        return
      }
      let expected = callSound == .captured ? FakeRecorder.echoProvenance : nil
      #expect(coordinator.record(id: meetingID)?.echoProvenance == expected)
      await Self.eventually("saved") {
        (try? harness.store.load(id: meetingID))?.echoProvenance == expected
      }
      #expect(try harness.store.load(id: meetingID).echoProvenance == expected)
      await coordinator.stop(reason: .user)
    }
  }

  @Test(
    "#4124: a call-sound failure reported while capture starts stays failed",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4124", "startup result overwrote it"))
  func earlyCallSoundFailureSurvivesTheStartupResult() async throws {
    let harness = try Harness()
    harness.callSound = true
    harness.recorderStart = .succeed(callSound: .captured)
    let coordinator = harness.coordinator
    // The check after capture is the last wait before Start applies the recorder's result: the
    // call-sound track fails there, as a tap rebuild that fails right after start would.
    harness.onDetectedCheck = { [harness] in
      guard let fail = harness.recorderFailure else { return }
      harness.recorderFailure = nil
      fail(.callSound, MeetingRecorder.CallSoundError.captureStopped("rebuild_failed"))
      await Self.eventually("failure applied", drainFiles: false) {
        coordinator.callSoundStatus == .failed
      }
    }
    let outcome = await coordinator.start(from: .detected, callApp: .zoom)
    guard case .recording(let meetingID) = outcome else {
      Issue.record("the Start did not record: \(outcome)")
      return
    }
    #expect(coordinator.callSoundStatus == .failed)
    #expect(coordinator.notice == .callSoundFailed)
    #expect(coordinator.record(id: meetingID)?.trackStatus[.callSound] == .failed)
    await Self.drainMeetingFiles()
    #expect(try harness.store.load(id: meetingID).trackStatus[.callSound] == .failed)
  }

  @Test(
    "#4124: an early call-sound failure whose save failed still ends failed",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4124", "rollback restored captured"))
  func earlyCallSoundFailureSurvivesAFailedSave() async throws {
    let harness = try Harness()
    harness.callSound = true
    harness.recorderStart = .succeed(callSound: .captured)
    let coordinator = harness.coordinator
    // The failure's own save fails, so the live record rolls back to "captured" before Start
    // applies the recorder's result.
    harness.onDetectedCheck = { [harness] in
      guard let fail = harness.recorderFailure else { return }
      harness.recorderFailure = nil
      harness.writeGate.failNext(1)
      fail(.callSound, MeetingRecorder.CallSoundError.captureStopped("rebuild_failed"))
      await Self.eventually("failed save rolled back", drainFiles: false) {
        coordinator.notice == .storageFailed
      }
    }
    let outcome = await coordinator.start(from: .detected, callApp: .zoom)
    guard case .recording(let meetingID) = outcome else {
      Issue.record("the Start did not record: \(outcome)")
      return
    }
    #expect(coordinator.callSoundStatus == .failed)
    #expect(coordinator.record(id: meetingID)?.trackStatus[.callSound] == .failed)
    await Self.drainMeetingFiles()
    #expect(try harness.store.load(id: meetingID).trackStatus[.callSound] == .failed)
  }

  // MARK: - Deletion

  @Test("deleting during a pass cancels it, waits for its drain, then removes row and folder")
  func deleteDuringPassAwaitsDrain() async throws {
    let harness = try Harness()
    let gate = Gate()
    harness.jobBehavior = { _ in
      // Stands in for a checkpoint save still running when the cancel arrives.
      await gate.wait()
      throw MeetingTranscriptionJob.JobError.cancelled
    }
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let record = try onlyMeeting(harness)
    await coordinator.stop(reason: .user)
    await Self.eventually("pass parked") { gate.parked }
    #expect(coordinator.isMeetingModelWorkActive == false)

    let deletion = Task { await coordinator.delete(meetingID: record.id) }
    await Self.eventually("cancelled") { harness.jobs.first?.cancelled == true }
    // Still draining: nothing removed yet, and the marker is durable.
    #expect(harness.removedRows.isEmpty)
    #expect(try harness.store.load(id: record.id).deletionRequested)
    #expect(coordinator.isWorkInFlight)

    gate.open()
    await deletion.value
    #expect(harness.removedRows == [record.transcriptID])
    #expect(
      FileManager.default.fileExists(atPath: harness.store.folder(for: record.id).path) == false)
    #expect(harness.saved.isEmpty)
    #expect(coordinator.meetings.isEmpty)
    #expect(coordinator.isWorkInFlight == false)
  }

  @Test("deleting while recording stops the recorder and removes everything")
  func deleteWhileRecording() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let record = try onlyMeeting(harness)
    await coordinator.delete(meetingID: record.id)
    #expect(harness.recorders.first?.stopCalls == 1)
    #expect(coordinator.phase == .idle)
    #expect(harness.activitiesBegun == harness.activitiesEnded)
    await Self.eventually("gone") { coordinator.meetings.isEmpty }
    #expect(
      FileManager.default.fileExists(atPath: harness.store.folder(for: record.id).path) == false)
    #expect(harness.saved.isEmpty)
  }

  @Test("deleting while the files still close waits for the Stop before removing anything")
  func deleteWhileStopping() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let record = try onlyMeeting(harness)
    let closing = Gate()
    try #require(harness.recorders.first).stopGate = closing
    let stopping = Task { await coordinator.stop(reason: .user) }
    await Self.eventually("stopping") { closing.parked }
    let deletion = Task { await coordinator.delete(meetingID: record.id) }
    await Self.eventually("marked") { coordinator.record(id: record.id)?.deletionRequested == true }
    // The files are still closing: nothing is removed yet.
    #expect(harness.removedRows.isEmpty)
    #expect(FileManager.default.fileExists(atPath: harness.store.folder(for: record.id).path))
    closing.open()
    await stopping.value
    await deletion.value
    #expect(harness.removedRows == [record.transcriptID])
    #expect(FileManager.default.fileExists(atPath: harness.store.folder(for: record.id).path) == false)
    #expect(harness.jobs.isEmpty)
    #expect(harness.saved.isEmpty)
  }

  @Test("History's Delete All marks every meeting before returning, then removes them")
  func deleteAllMarksFirst() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.livePassFinished(coordinator, meetingID)

    #expect(await coordinator.deleteForHistoryDeleteAll(meetingIDs: [meetingID]))
    // Durable when the awaited marking answers, before History empties its own store.
    #expect(try harness.store.load(id: meetingID).deletionRequested)
    await Self.eventually("gone") { coordinator.meetings.isEmpty }
    #expect(
      FileManager.default.fileExists(atPath: harness.store.folder(for: meetingID).path) == false)
  }

  @MainActor
  final class SettledFlag {
    var settled = false
  }

  /// #4102: the window keeps working while Delete All's mark is held. The main-actor work is
  /// what releases the held mark, so a Delete All that blocked the main actor would sit out its
  /// second, refuse, and settle before that work ran.
  @Test("Delete All's held mark leaves the main actor free, and work it runs releases the mark")
  func deleteAllMarkKeepsMainActorFree() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    let gate = harness.writeGate
    gate.arm()
    defer { gate.release.signal() }
    let flag = SettledFlag()
    let deleting = Task { @MainActor in
      let marked = await coordinator.deleteForHistoryDeleteAll(meetingIDs: [meetingID])
      flag.settled = true
      return marked
    }
    try #require(
      await Task.detached { Self.waitBlocking(gate.entered) }.value == .success,
      "the mark never reached the writer")
    await Task { @MainActor in
      #expect(flag.settled == false, "Delete All settled before the main actor could run")
      gate.release.signal()
    }.value
    #expect(await deleting.value, "the mark landed inside its second")
    #expect(gate.timedOut.withLock { $0 } == false)
    #expect(try harness.store.load(id: meetingID).deletionRequested)
  }

  /// #3147 retention: a finished meeting's audio is removed only through its owner's Delete audio
  /// path, only while it is still eligible, and only a durable removal counts.
  @Test("retention removes a ready meeting's audio only when still eligible, and keeps its text")
  func retentionRemovesReadyMeetingAudio() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    let candidates = await coordinator.audioRetentionCandidates()
    #expect(candidates.map(\.meetingID) == [meetingID])
    let endedAt = try #require(candidates.first?.endedAt)

    #expect(
      await coordinator.removeAudioForRetention(meetingID: meetingID, stillEligible: { _ in false })
        == .skipped, "the policy changed since the scan")
    #expect(try harness.store.load(id: meetingID).audioKept)
    var askedWith: Date?
    #expect(
      await coordinator.removeAudioForRetention(
        meetingID: meetingID, stillEligible: { askedWith = $0; return true }) == .removed)
    #expect(askedWith == endedAt)
    let record = try harness.store.load(id: meetingID)
    #expect(record.audioKept == false)
    #expect(record.state == .ready, "the meeting and its text stay")
    #expect(try harness.store.segmentFiles(meeting: meetingID).isEmpty)
    #expect(await coordinator.audioRetentionCandidates().isEmpty)
    #expect(
      await coordinator.removeAudioForRetention(meetingID: meetingID, stillEligible: { _ in true })
        == .skipped, "nothing left to remove")
  }

  @Test("retention skips a meeting whose audio Save audio is mixing (#4799)")
  func retentionSkipsExportingMeeting() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    let exporting = ExportingIDs([meetingID])
    coordinator.isExportingAudio = { exporting.ids.contains($0) }

    #expect(
      await coordinator.removeAudioForRetention(meetingID: meetingID, stillEligible: { _ in true })
        == .skipped)
    #expect(try harness.store.load(id: meetingID).audioKept, "kept while it is being saved")

    exporting.ids = []
    #expect(
      await coordinator.removeAudioForRetention(meetingID: meetingID, stillEligible: { _ in true })
        == .removed)
  }

  @Test("Save audio's snapshot: offered for a ready meeting, never while recording or removing (#4799)")
  func audioExportSnapshotAdmission() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    let gate = harness.writeGate
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    #expect(coordinator.audioExportSnapshot(meetingID: meetingID) == nil, "still recording")
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }

    let record = try #require(coordinator.record(id: meetingID))
    let snapshot = try #require(coordinator.audioExportSnapshot(meetingID: meetingID))
    #expect(
      snapshot.source
        == MeetingPlaybackSource(record: record, folder: harness.store.folder(for: meetingID)))
    #expect(snapshot.source.durationMs == record.recordedDurationMs)
    #expect(snapshot.source.durationMs > 0)
    #expect(coordinator.audioExportSnapshot(meetingID: meetingID) == snapshot, "stable")

    // Delete audio claims the meeting before its save lands: no snapshot from that moment.
    gate.holdNext { $0.id == meetingID && !$0.audioKept }
    let removing = Task { await coordinator.deleteAudio(meetingID: meetingID) }
    // Off the main actor: a blocking wait there would stall the save it waits on.
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    #expect(coordinator.audioExportSnapshot(meetingID: meetingID) == nil)
    gate.release.signal()
    await removing.value
    #expect(gate.timedOut.withLock { $0 } == false, "a held write waited out its bound")
    #expect(coordinator.audioExportSnapshot(meetingID: meetingID) == nil, "no audio kept")
  }

  @Test("History Delete All's mark refuses Save audio before the saved record changes (#4799)")
  func audioExportSnapshotSeesDeleteAllIntent() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    let gate = harness.writeGate
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    #expect(coordinator.audioExportSnapshot(meetingID: meetingID) != nil)

    gate.holdNext { $0.id == meetingID && $0.deletionRequested }
    let marking = Task { await coordinator.deleteForHistoryDeleteAll(meetingIDs: [meetingID]) }
    // Off the main actor: a blocking wait there would stall the mark it waits on.
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    // The saved record still plays; the deletion is only intended.
    #expect(coordinator.playbackSource(meetingID: meetingID) != nil)
    #expect(coordinator.audioExportSnapshot(meetingID: meetingID) == nil)
    gate.release.signal()
    _ = await marking.value
    #expect(gate.timedOut.withLock { $0 } == false, "a held write waited out its bound")
  }

  @Test("Save audio's menu row: none while recording, offered when ready, none while the page is busy (#4799)")
  func audioExportMenuRow() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    let export = HistoryAudioExport(
      effects: HistoryAudioExport.Effects(
        chooseURL: { _ in nil }, reveal: { _ in }, notify: { _, _ in }))
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    // The card's call and the page's call.
    #expect(export.meetingMenuItem(meetingID: meetingID, meetings: coordinator, start: {}) == nil)
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    #expect(export.meetingMenuItem(meetingID: meetingID, meetings: coordinator, start: {}) != nil)
    #expect(
      export.meetingMenuItem(
        meetingID: meetingID, meetings: coordinator, actionInFlight: true, start: {}) == nil)
    await coordinator.deleteAudio(meetingID: meetingID)
    #expect(export.meetingMenuItem(meetingID: meetingID, meetings: coordinator, start: {}) == nil)
  }

  @Test("a save overtaken by Delete audio or Delete All is reported deleted, not changed (#4799)")
  func audioExportCheckSeesRemovalBeforeSave() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    let gate = harness.writeGate
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }

    // Delete audio, held before its save lands: the saved record still keeps the audio.
    let first = HistoryAudioExport.meeting(
      meetingID: meetingID, defaultName: "Meeting", meetings: coordinator, window: { nil })
    #expect(await first.admit() != nil)
    #expect(first.check() == .deliverable)
    gate.holdNext { $0.id == meetingID && !$0.audioKept }
    let removing = Task { await coordinator.deleteAudio(meetingID: meetingID) }
    // Off the main actor: a blocking wait there would stall the save it waits on.
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    #expect(coordinator.record(id: meetingID)?.audioKept == true, "saved record unchanged")
    #expect(first.check() == .deleted)
    gate.release.signal()
    await removing.value
    #expect(gate.timedOut.withLock { $0 } == false, "a held write waited out its bound")
  }

  @Test("a save overtaken by History Delete All's mark is reported deleted (#4799)")
  func audioExportCheckSeesDeleteAllMark() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    let gate = harness.writeGate
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    let request = HistoryAudioExport.meeting(
      meetingID: meetingID, defaultName: "Meeting", meetings: coordinator, window: { nil })
    #expect(await request.admit() != nil)

    gate.holdNext { $0.id == meetingID && $0.deletionRequested }
    let marking = Task { await coordinator.deleteForHistoryDeleteAll(meetingIDs: [meetingID]) }
    // Off the main actor: a blocking wait there would stall the mark it waits on.
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    #expect(coordinator.record(id: meetingID)?.deletionRequested == false, "saved record unchanged")
    #expect(request.check() == .deleted)
    gate.release.signal()
    _ = await marking.value
    #expect(gate.timedOut.withLock { $0 } == false, "a held write waited out its bound")
  }

  @Test("a save overtaken by deleting the meeting itself is refused and reported deleted (#4799)")
  func audioExportCheckSeesMeetingDeletion() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    let gate = harness.writeGate
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    let request = HistoryAudioExport.meeting(
      meetingID: meetingID, defaultName: "Meeting", meetings: coordinator, window: { nil })
    #expect(await request.admit() != nil)

    // Delete meeting claims it at once; its mark is held before the saved record changes.
    gate.holdNext { $0.id == meetingID && $0.deletionRequested }
    let deleting = Task { await coordinator.delete(meetingID: meetingID) }
    // Off the main actor: a blocking wait there would stall the mark it waits on.
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    #expect(coordinator.record(id: meetingID)?.deletionRequested == false, "saved record unchanged")
    #expect(coordinator.audioExportSnapshot(meetingID: meetingID) == nil)
    #expect(request.check() == .deleted)
    gate.release.signal()
    _ = await deleting.value
    #expect(gate.timedOut.withLock { $0 } == false, "a held write waited out its bound")
  }

  @Test("a snapshot whose inventory differs only by a frame count is not equal (#4799)")
  func audioExportSnapshotEqualityIncludesFrames() {
    let id = UUID()
    let folder = URL(filePath: "/tmp/meeting")
    func snapshot(frames: Int) -> MeetingAudioExportSnapshot {
      var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
      record.segments = [
        .microphone: [
          MeetingSegmentInfo(index: 1, fileName: "mic-00001-s000000000.caf", startMs: 0, frameCount: frames)
        ]
      ]
      return MeetingAudioExportSnapshot(
        meetingID: id, segments: record.segments,
        source: MeetingPlaybackSource(record: record, folder: folder))
    }
    #expect(snapshot(frames: 16_000) == snapshot(frames: 16_000))
    #expect(snapshot(frames: 16_000) != snapshot(frames: 15_999))
    #expect(
      snapshot(frames: 16_000).source.files[.microphone]?.map(\.url)
        == [folder.appendingPathComponent("mic-00001-s000000000.caf")])
  }

  @Test("a meeting audio file that cannot be removed counts as failed, never as removed")
  func retentionReportsFailedFileRemoval() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    let segment = try #require(try harness.store.segmentFiles(meeting: meetingID).first)
    try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: segment.url.path)
    defer {
      try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: segment.url.path)
    }

    #expect(
      await coordinator.removeAudioForRetention(meetingID: meetingID, stillEligible: { _ in true })
        == .failed)
    #expect(FileManager.default.fileExists(atPath: segment.url.path), "the file is still there")
    #expect(
      try harness.store.load(id: meetingID).audioKept == false,
      "the deletion mark stays, so the next launch retries the files")
  }

  @Test("a meeting whose transcription failed still has its audio offered for expiry")
  func retentionIncludesFailedMeetings() async throws {
    struct TranscriptionFailed: Error {}
    let harness = try Harness()
    harness.jobBehavior = { _ in throw TranscriptionFailed() }
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("failed") {
      coordinator.record(id: meetingID)?.state == .failed && coordinator.processing == nil
    }
    #expect(await coordinator.audioRetentionCandidates().map(\.meetingID) == [meetingID])
    #expect(
      await coordinator.removeAudioForRetention(meetingID: meetingID, stillEligible: { _ in true })
        == .removed)
    #expect(try harness.store.load(id: meetingID).audioKept == false)
  }

  @Test("retention never offers or removes a meeting that is still recording")
  func retentionLeavesActiveMeetings() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    #expect(await coordinator.audioRetentionCandidates().isEmpty)
    #expect(
      await coordinator.removeAudioForRetention(meetingID: meetingID, stillEligible: { _ in true })
        == .skipped)
    await coordinator.stop(reason: .user)
  }

  @Test("Delete all meeting audio removes saved meetings' audio, keeps them, skips a recording one")
  func deleteAllAudioKeepsMeetings() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let saved = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: saved)?.state == .ready && coordinator.processing == nil
    }
    await coordinator.start(from: .history)
    let recording = try #require(harness.store.loadAll().compactMap { listing -> UUID? in
      if case .meeting(let record) = listing, record.id != saved { return record.id }
      return nil
    }.first)

    let result = await coordinator.deleteAllAudio()

    #expect(result == MeetingCoordinator.BulkAudioDeletion(removed: 1, skipped: 1, failed: 0))
    #expect(try harness.store.load(id: saved).audioKept == false)
    #expect(try harness.store.load(id: saved).state == .ready, "the meeting and its text stay")
    #expect(try harness.store.segmentFiles(meeting: saved).isEmpty)
    #expect(try harness.store.load(id: recording).audioKept, "a recording meeting keeps its audio")
    await coordinator.stop(reason: .user)
  }

  @Test("Delete all meeting audio again finishes a removal an earlier click could not")
  func deleteAllAudioRetriesLeftoverFiles() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    let segment = try #require(try harness.store.segmentFiles(meeting: meetingID).first)
    try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: segment.url.path)

    let first = await coordinator.deleteAllAudio()
    #expect(first == MeetingCoordinator.BulkAudioDeletion(removed: 0, skipped: 0, failed: 1))
    #expect(try harness.store.load(id: meetingID).audioKept == false, "marked as deleted")
    #expect(FileManager.default.fileExists(atPath: segment.url.path))

    try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: segment.url.path)
    let second = await coordinator.deleteAllAudio()

    #expect(second == MeetingCoordinator.BulkAudioDeletion(removed: 1, skipped: 0, failed: 0))
    #expect(try harness.store.segmentFiles(meeting: meetingID).isEmpty)
    #expect(try harness.store.load(id: meetingID).state == .ready, "the meeting and its text stay")
    let third = await coordinator.deleteAllAudio()
    #expect(third == MeetingCoordinator.BulkAudioDeletion(), "an empty meeting is not counted again")
  }

  /// #3147: a meeting's player stops before its audio or its folder is removed.
  @Test("deleting a meeting's audio or the meeting stops its player before the files go")
  func meetingDeletionsStopPlayback() async throws {
    for wholeMeeting in [false, true] {
      let harness = try Harness()
      let coordinator = harness.coordinator
      let arbiter = PlaybackArbiter()
      coordinator.playbackArbiter = arbiter
      await coordinator.start(from: .history)
      let meetingID = try onlyMeeting(harness).id
      await coordinator.stop(reason: .user)
      await Self.eventually("ready") {
        coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
      }
      let source = try #require(coordinator.playbackSource(meetingID: meetingID))
      let output = MeetingPlaybackControllerTests.FakeOutput()
      var segmentsAtStop: Int?
      output.onStop = {
        segmentsAtStop = (try? harness.store.segmentFiles(meeting: meetingID).count) ?? 0
      }
      let player = MeetingPlaybackController(
        source: source, output: output, meetingID: meetingID, arbiter: arbiter)
      player.play()
      #expect(player.state == .playing)
      #expect(try harness.store.segmentFiles(meeting: meetingID).isEmpty == false)

      if wholeMeeting {
        #expect(await coordinator.delete(meetingID: meetingID))
      } else {
        await coordinator.deleteAudio(meetingID: meetingID)
      }

      #expect(player.state == .unavailable, wholeMeeting ? "meeting deleted" : "audio deleted")
      #expect((segmentsAtStop ?? 0) > 0, "playback stopped while the audio files were still there")
      #expect(
        ((try? harness.store.segmentFiles(meeting: meetingID).count) ?? 0) == 0,
        "then the audio files went")
      player.play()
      #expect(player.state == .unavailable, "never plays again")
    }
  }

  @Test("deleting only the audio keeps the meeting and stops a queued one from processing")
  func deleteAudioOnly() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }

    await coordinator.deleteAudio(meetingID: meetingID)
    let record = try harness.store.load(id: meetingID)
    #expect(record.audioKept == false)
    #expect(record.state == .ready)
    #expect(try harness.store.segmentFiles(meeting: meetingID).isEmpty)
    // No audio, so Retry has nothing to run.
    await coordinator.transcribeAgain(meetingID: meetingID, engine: .parakeet)
    #expect(try harness.store.load(id: meetingID).state == .ready)
    #expect(harness.jobs.count == 1)
  }

  @Test("Delete audio during the pass's first save is refused: the pass owns the meeting from its start")
  func deleteAudioRefusedWhilePassClaims() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    let gate = harness.writeGate
    gate.holdNext { $0.state == .processing }
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    // Stop ends by saving the notes, which queue behind the held save: it runs on its own.
    let stopping = Task { await coordinator.stop(reason: .user) }
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    // The `.processing` save is held: the pass already owns the meeting (#3994).
    #expect(coordinator.processing?.meetingID == meetingID)
    await coordinator.deleteAudio(meetingID: meetingID)
    gate.release.signal()
    await stopping.value
    #expect(gate.timedOut.withLock { $0 } == false, "Delete audio waited behind the held save")
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    let record = try harness.store.load(id: meetingID)
    #expect(record.audioKept)
    #expect(try !harness.store.segmentFiles(meeting: meetingID).isEmpty, "the pass's audio stays")
  }

  @Test("a queued meeting whose Delete audio is still saving is never picked up by the queue")
  func queueSkipsAudioBeingRemoved() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    let gate = harness.writeGate
    // The disk fills during each recording: after each Stop the meeting stays queued and the
    // queue waits (a Start itself needs the space).
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    harness.freeBytes = 10
    await coordinator.stop(reason: .user)
    harness.freeBytes = 50_000_000_000
    await coordinator.start(from: .history)
    let otherID = try #require(coordinator.meetings.first { $0.id != meetingID }?.id)
    harness.freeBytes = 10
    await coordinator.stop(reason: .user)
    await Self.eventually("waits for space") {
      coordinator.queueWaitsForSpace && coordinator.record(id: otherID)?.state == .queued
    }
    gate.holdNext { $0.id == meetingID && !$0.audioKept }
    let removing = Task { await coordinator.deleteAudio(meetingID: meetingID) }
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    // Space is back and Transcribe again on the other meeting restarts the queue while the
    // Delete audio save is held: the saved list still shows the first meeting queued.
    harness.freeBytes = 50_000_000_000
    await coordinator.transcribeAgain(meetingID: otherID, engine: .parakeet)
    gate.release.signal()
    await removing.value
    #expect(gate.timedOut.withLock { $0 } == false, "a held write waited out its bound")
    await Self.eventually("other ready") { coordinator.record(id: otherID)?.state == .ready }
    let record = try harness.store.load(id: meetingID)
    #expect(record.state == .failed)
    #expect(record.failureCode == "audio_deleted")
    let passWrites = harness.writeGate.written.withLock { $0 }
      .filter { $0.id == meetingID && $0.state == .processing }
    #expect(passWrites.isEmpty, "no pass ever started on the meeting whose audio was going")
  }

  @Test("a pass whose first save fails lets go of the meeting: it stays queued and can be deleted")
  func failedClaimSaveReleases() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    harness.writeGate.failWrites(inState: .processing)
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("queue stopped") {
      coordinator.processing == nil && !coordinator.hasFinalPassWork
    }
    #expect(coordinator.record(id: meetingID)?.state == .queued)
    #expect(harness.jobs.isEmpty, "no pass job was made")
    await coordinator.delete(meetingID: meetingID)
    #expect(!FileManager.default.fileExists(atPath: harness.store.folder(for: meetingID).path))
  }

  @Test("deleting a meeting while its pass's first save is held waits for the claim, then removes it")
  func deleteDuringHeldClaim() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    let gate = harness.writeGate
    gate.holdNext { $0.state == .processing }
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    let stopping = Task { await coordinator.stop(reason: .user) }
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    #expect(coordinator.playbackSource(meetingID: meetingID) != nil, "not yet being deleted")
    let deleting = Task { await coordinator.delete(meetingID: meetingID) }
    // The deletion has begun (it claims the meeting at once; its mark waits behind the held
    // save). Waited on directly: `eventually` would drain the file queue, which is held.
    await MeetingWorkAdmission.waitUntil { coordinator.playbackSource(meetingID: meetingID) == nil }
    #expect(FileManager.default.fileExists(atPath: harness.store.folder(for: meetingID).path))
    gate.release.signal()
    await stopping.value
    await deleting.value
    #expect(harness.jobs.isEmpty, "no pass job for the meeting being deleted")
    #expect(gate.timedOut.withLock { $0 } == false, "a held write waited out its bound")
    #expect(coordinator.processing == nil)
    #expect(!FileManager.default.fileExists(atPath: harness.store.folder(for: meetingID).path))
  }

  @Test("a quit while the pass's first save is held lets go of the claim and starts no pass")
  func quitDuringHeldClaim() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    let gate = harness.writeGate
    gate.holdNext { $0.state == .processing }
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    let stopping = Task { await coordinator.stop(reason: .user) }
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    coordinator.prepareForTermination(deadline: .now() + 0.5)
    gate.release.signal()
    await stopping.value
    #expect(gate.timedOut.withLock { $0 } == false, "a held write waited out its bound")
    await Self.eventually("claim released") { coordinator.processing == nil }
    #expect(harness.jobs.isEmpty, "no pass job after the quit")
    #expect(try !harness.store.segmentFiles(meeting: meetingID).isEmpty, "the audio stays for the relaunch")
  }

  @Test("Delete audio saves the decision before any file goes, and a launch finishes a cut-short removal")
  func deleteAudioIsDurableFirst() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    #expect(try !harness.store.segmentFiles(meeting: meetingID).isEmpty)

    // The record write is held: no file has been removed before the decision is on disk.
    harness.writeGate.arm()
    let removing = Task { await coordinator.deleteAudio(meetingID: meetingID) }
    let gate = harness.writeGate
    let entered = await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        continuation.resume(returning: gate.entered.wait(timeout: .now() + 10))  // deadline-fallback: around the write signal
      }
    }
    #expect(entered == .success)
    #expect(try !harness.store.segmentFiles(meeting: meetingID).isEmpty, "files stay until then")
    gate.release.signal()
    await removing.value
    #expect(try harness.store.load(id: meetingID).audioKept == false)
    #expect(try harness.store.segmentFiles(meeting: meetingID).isEmpty)

    // An exit after the decision and before the files went: the next launch removes them.
    var cut = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try harness.store.create(cut)
    try MeetingAudioFixture.writeSegment(
      in: harness.store.folder(for: cut.id), track: .microphone, index: 1, startMs: 0,
      frames: 16_000)
    cut.state = .ready
    cut.audioKept = false
    try harness.store.save(cut)
    #expect(try !harness.store.segmentFiles(meeting: cut.id).isEmpty)
    let relaunched = MeetingCoordinator(dependencies: harness.dependencies())
    relaunched.launch()
    await Self.eventually("listed") { relaunched.record(id: cut.id) != nil }
    // The files are not observable state: polled, with a deadline.
    var gone = false
    for _ in 0..<50 where !gone {
      gone = (try? harness.store.segmentFiles(meeting: cut.id).isEmpty) == true
      if !gone { try await Task.sleep(for: .milliseconds(100)) }  // deadline-fallback: disk is not observable
    }
    #expect(gone, "the launch removed the audio the record says is deleted")
    #expect(try harness.store.load(id: cut.id).audioKept == false)
  }

  @Test(
    "#4118: a burst of short segments writes a few small records, and Stop saves every segment",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4118", "O(n²) record rewrites"))
  func segmentBurstWritesBoundedRecords() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    let recorder = try #require(harness.recorders.first)
    await Self.drainMeetingFiles()
    let before = harness.writeGate.written.withLock { $0.count }

    func piece(_ index: Int, startMs: Int) -> MeetingSegmentInfo {
      MeetingSegmentInfo(
        index: index, fileName: "system-\(index).caf", startMs: startMs, frameCount: 160)
    }
    func recordingWrites() -> [MeetingRecord] {
      harness.writeGate.written.withLock { Array($0.dropFirst(before)) }
        .filter { $0.state == .recording }
    }
    // Burst A: 1,000 call-sound pieces of 10 ms, 20 ms apart (to 19.99 s): the first save.
    let readsBeforeA = harness.freeBytesReads
    let burstA = (1...1_000).map { piece($0, startMs: ($0 - 1) * 20) }
    for info in burstA { recorder.onSegment(.callSound, info) }
    await Self.eventually("burst A saved and its update done") {
      coordinator.record(id: meetingID)?.recordedDurationMs == 19_990
        && harness.freeBytesReads > readsBeforeA
    }
    // Burst B ends 25 s after A's save: its update runs (one free-space read) and saves nothing.
    let readsBeforeB = harness.freeBytesReads
    let burstB = (1_001...2_250).map { piece($0, startMs: ($0 - 1) * 20) }
    for info in burstB { recorder.onSegment(.callSound, info) }
    await Self.eventually("burst B's update ran") { harness.freeBytesReads > readsBeforeB }
    await Self.drainMeetingFiles()
    #expect(recordingWrites().count == 1, "a save came before 30 s of recorded audio")
    // One more piece ends 30.02 s after A's save: the second save.
    let last = piece(2_251, startMs: 50_000)
    recorder.onSegment(.callSound, last)
    await Self.eventually("the newest piece saved") {
      coordinator.record(id: meetingID)?.recordedDurationMs == 50_010
    }
    let expected = burstA + burstB + [last]

    // Low disk keeps the queue from starting the pass, whose folder scan would replace the list.
    harness.freeBytes = 0
    await coordinator.stop(reason: .user)
    await Self.drainMeetingFiles()
    let writes = harness.writeGate.written.withLock { Array($0.dropFirst(before)) }
    let recording = writes.filter { $0.state == .recording }
    #expect(recording.count == 2)
    #expect(recording.allSatisfy { $0.segments.values.reduce(0) { $0 + $1.count } <= 2 })
    let stopped = try #require(writes.first { $0.state == .queued })
    #expect(stopped.segments[.callSound] == expected)
  }

  #if DEBUG
    @Test(
      "#4893: a held disk read at segment end leaves the app running, and its late low answer leaves the next meeting recording",
      .bug("https://github.com/saurabhav88/EnviousWispr/issues/4893", "meeting disk check on main"))
    func slowDiskReadAtSegmentEndKeepsAppResponsive() async throws {
      let harness = try Harness()
      let coordinator = harness.coordinator
      coordinator.segmentFinalizedForTesting = { harness.segmentsFinalized.append($0) }
      await coordinator.start(from: .history)
      let first = try #require(coordinator.meetings.first?.id)
      let recorder = try #require(harness.recorders.first)
      await Self.drainMeetingFiles()
      let gate = Gate()
      harness.freeBytesGate = gate
      recorder.onSegment(
        .callSound,
        MeetingSegmentInfo(index: 1, fileName: "system-1.caf", startMs: 0, frameCount: 160))
      // The main actor keeps running while the read is held: this wait runs on it.
      await Self.eventually("segment read parked") { gate.parked }
      await coordinator.stop(reason: .user)
      await coordinator.start(from: .history)
      harness.freeBytes = 0
      gate.open()
      await Self.eventually("first meeting's segment update returned") {
        harness.segmentsFinalized.contains(first)
      }
      #expect(coordinator.isRecording && coordinator.meetings.first?.id != first)
      #expect(coordinator.notice != .stoppedLowDisk, "a late low read stopped the next meeting")
    }

    @Test(
      "#4893: Start waits for its disk read as Starting; a low answer refuses, a Stop supersedes")
    func startAwaitsDiskRead() async throws {
      let harness = try Harness()
      let coordinator = harness.coordinator
      harness.freeBytes = 10
      let gate = Gate()
      harness.freeBytesGate = gate
      let first = Task { await coordinator.start(from: .history) }
      await Self.eventually("Start read parked") { gate.parked }
      #expect(coordinator.phase == .starting)
      #expect(await coordinator.start(from: .menu) == .notIdle)
      gate.open()
      #expect(await first.value == .refused(.lowDisk))
      #expect(coordinator.phase == .idle && coordinator.notice == .lowDisk)
      #expect(harness.settleCalls == 0)
      let gate2 = Gate()
      harness.freeBytesGate = gate2
      let second = Task { await coordinator.start(from: .history) }
      await Self.eventually("second Start read parked") { gate2.parked }
      await coordinator.stop(reason: .user)
      gate2.open()
      #expect(await second.value == .superseded(meetingID: nil))
    }

    @Test("#4893: a meeting deleted during the queue's disk read is skipped, notice untouched")
    func queueSkipsMeetingDeletedDuringDiskRead() async throws {
      let harness = try Harness()
      var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
      try harness.store.create(record)
      record.state = .recording
      try harness.store.save(record)
      try MeetingAudioFixture.writeSegment(
        in: harness.store.folder(for: record.id), index: 1, startMs: 0, frames: 8_000)
      harness.freeBytes = 0
      let gate = Gate()
      harness.freeBytesGate = gate
      let coordinator = harness.coordinator
      coordinator.launch()
      await Self.eventually("queue read parked") { gate.parked }
      #expect(await coordinator.delete(meetingID: record.id))
      gate.open()
      await coordinator.waitForQueueIdleForTesting()
      #expect(coordinator.notice != .lowDisk && !coordinator.queueWaitsForSpace)
    }

    @Test(
      "#5232: a Delete, Delete audio or Delete All whose save fails while the queue skipped the meeting still gets it transcribed",
      .bug("https://github.com/saurabhav88/EnviousWispr/issues/5232", "failed delete strands a queued meeting"),
      // Busy once: a skipped meeting is not counted as tried, whichever removal skipped it.
      arguments: zip(["delete", "audio", "all", "delete"], [false, false, false, true]))
    func failedRemovalDuringDrainRequeues(removal: String, busy: Bool) async throws {
      let harness = try Harness()
      func recovered(_ createdAt: Date) throws -> MeetingRecord {
        var record = MeetingRecord(
          createdAt: createdAt, engine: .parakeet, trackStatus: [.microphone: .captured])
        try harness.store.create(record)
        record.state = .recording
        try harness.store.save(record)
        try MeetingAudioFixture.writeSegment(
          in: harness.store.folder(for: record.id), index: 1, startMs: 0, frames: 8_000)
        return record
      }
      // The older meeting is selected first; `busy` adds a newer one whose pass is held.
      let id = try recovered(Date(timeIntervalSinceNow: -60)).id
      let other = busy ? try recovered(Date()).id : nil
      let hold = Gate()
      let firstJob = SettledFlag()
      if busy {
        harness.jobBehavior = { _ in
          if !firstJob.settled {
            firstJob.settled = true
            await hold.wait()
          }
          return Self.result()
        }
      }
      let disk = Gate()
      harness.freeBytesGate = disk
      let gate = harness.writeGate
      let mark: @Sendable (MeetingRecord) -> Bool = { $0.deletionRequested || !$0.audioKept }
      gate.holdNext(where: mark)
      gate.failWrites(where: mark)
      let coordinator = harness.coordinator
      coordinator.launch()
      await Self.eventually("queue read parked") { disk.parked }
      let removing = Task {
        switch removal {
        case "audio": await coordinator.deleteAudio(meetingID: id)
        case "all": await coordinator.deleteForHistoryDeleteAll(meetingIDs: [id])
        default: await coordinator.delete(meetingID: id)
        }
      }
      let entered = await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
          continuation.resume(returning: gate.entered.wait(timeout: .now() + 10))  // deadline-fallback: around the write signal
        }
      }
      // The queue passes over the meeting while its removal is saved, and either ends or runs
      // the other meeting.
      disk.open()
      if let other {
        // Claimed before its save, which waits behind the held mark in the one writer.
        await Self.eventually("other pass claimed", drainFiles: false) {
          coordinator.processing?.meetingID == other
        }
      } else {
        // Bounded, and the write is released either way.
        await Self.eventually("queue idle", drainFiles: false) { !coordinator.hasFinalPassWork }
      }
      gate.release.signal()
      #expect(entered == .success)
      #expect(await removing.value == false)
      #expect(gate.timedOut.withLock { $0 } == false)
      if busy { await Self.eventually("other pass held") { hold.parked } }
      hold.open()
      // Transcribed after the failed removal, and its transcript reached History.
      await Self.livePassFinished(coordinator, id)
      #expect(harness.saved.contains { $0.meetingID == id })
    }

    @Test(
      "#5232: with every save failing, Delete All never makes the queue retry a meeting on its own",
      .bug("https://github.com/saurabhav88/EnviousWispr/issues/5232", "failed delete strands a queued meeting"))
    func failingDeleteAllNeverStormsTheQueue() async throws {
      let harness = try Harness()
      var ids: [UUID] = []
      for _ in 0..<2 {
        var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
        try harness.store.create(record)
        record.state = .queued
        try harness.store.save(record)
        try MeetingAudioFixture.writeSegment(
          in: harness.store.folder(for: record.id), index: 1, startMs: 0, frames: 8_000)
        ids.append(record.id)
      }
      let admissions = OSAllocatedUnfairLock(initialState: [UUID: Int]())
      harness.writeGate.failWrites { record in
        if record.state == .processing {
          admissions.withLock { $0[record.id, default: 0] += 1 }
        }
        return true
      }
      let expected = Dictionary(uniqueKeysWithValues: ids.map { ($0, 1) })
      let coordinator = harness.coordinator
      coordinator.launch()
      await coordinator.waitForLaunchRecoveryForTesting()
      await Self.eventually("launch drain ended") { !coordinator.hasFinalPassWork }
      // The launch drain tried each meeting once; its start could not be saved.
      #expect(admissions.withLock { $0 } == expected)
      #expect(await coordinator.deleteForHistoryDeleteAll(meetingIDs: ids) == false)
      // Bounded: a queue that retried without end fails here instead of stalling the run.
      await Self.eventually("queue idle") { !coordinator.hasFinalPassWork }
      // Each failed mark made its meeting eligible again; neither was tried again.
      #expect(admissions.withLock { $0 } == expected)
      #expect(ids.allSatisfy { coordinator.record(id: $0)?.state == .queued })
    }

  #endif

  @Test("#4118: an interrupted meeting offers no playback until its pass ends")
  func interruptedMeetingPlaysOnlyAfterItsPass() async throws {
    let harness = try Harness()
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try harness.store.create(record)
    record.state = .recording
    try harness.store.save(record)
    try MeetingAudioFixture.writeSegment(
      in: harness.store.folder(for: record.id), index: 1, startMs: 0, frames: 8_000)
    // Low disk holds the recovered meeting in the queue.
    harness.freeBytes = 0
    let coordinator = harness.coordinator
    coordinator.launch()
    // #4218: queued is written before the drain starts; wait until the drain has met the low
    // disk and holds the queue, or it can take the meeting itself once space returns.
    await Self.eventually("recovered and held for space") {
      coordinator.record(id: record.id)?.state == .queued
        && coordinator.record(id: record.id)?.wasInterrupted == true
        && coordinator.queueWaitsForSpace
    }
    #expect(coordinator.playbackSource(meetingID: record.id) == nil)
    harness.freeBytes = 50_000_000_000
    #expect(await coordinator.transcribeAgain(meetingID: record.id, engine: .parakeet))
    await Self.eventually("ready") { coordinator.record(id: record.id)?.state == .ready }
    #expect(coordinator.playbackSource(meetingID: record.id) != nil)
  }

  // MARK: - Launch recovery

  @Test(
    "launch recovers interrupted and processing meetings, finishes deletions, leaves ready alone")
  func launchRecovery() async throws {
    let harness = try Harness()
    func make(_ state: MeetingState, deletion: Bool = false) throws -> MeetingRecord {
      var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
      try harness.store.create(record)
      record.state = state
      record.deletionRequested = deletion
      try harness.store.save(record)
      // A crash leaves the in-progress file partial; recovery promotes it.
      try MeetingAudioFixture.writeSegment(
        in: harness.store.folder(for: record.id), index: 1, startMs: 0, frames: 8_000,
        partial: state == .recording)
      return record
    }
    let crashed = try make(.recording)
    let midPass = try make(.processing)
    let ready = try make(.ready)
    let deleted = try make(.ready, deletion: true)
    let readyBytes = try Data(contentsOf: harness.store.recordURL(for: ready.id))

    let coordinator = harness.coordinator
    coordinator.launch()
    coordinator.launch()
    await Self.eventually("both processed") {
      Self.livePassHasFinished(coordinator, crashed.id)
        && Self.livePassHasFinished(coordinator, midPass.id)
        && coordinator.record(id: deleted.id) == nil
    }
    #expect(harness.jobs.count == 2)
    #expect(harness.saved.count == 2)
    #expect(try harness.store.load(id: crashed.id).wasInterrupted == true)
    #expect(try harness.store.load(id: crashed.id).segments[.microphone]?.count == 1)
    #expect(try Data(contentsOf: harness.store.recordURL(for: ready.id)) == readyBytes)
    #expect(harness.removedRows == [deleted.transcriptID])
  }

  @Test(
    "a second interruption stops automatic meeting transcription and leaves a manual retry",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4388", "meeting launch crash loop"))
  func launchStopsAfterInterruptedAutomaticRetry() async throws {
    let initial = try Harness()
    initial.jobBehavior = { _ in
      let text = "hello there"
      return Self.result(
        text: text,
        turns: [
          Turn(
            id: "mic-1", speakerId: "mic:1", startMs: 0, endMs: 500,
            originalTextRange: 0..<text.utf16.count)
        ])
    }
    let original = initial.coordinator
    await original.start(from: .history)
    let id = try onlyMeeting(initial).id
    await original.stop(reason: .user)
    await Self.livePassFinished(original, id)
    let prior = try #require(initial.saved.first)
    let priorGeneration = try #require(prior.meetingTranscriptAttemptID)
    let audio = try initial.store.segmentFiles(meeting: id).map { try Data(contentsOf: $0.url) }
    try #require(audio.isEmpty == false)
    initial.historyFiles[prior.id] = prior

    let firstPass = Gate()
    defer { firstPass.open() }
    initial.jobBehavior = { _ in
      await firstPass.wait()
      throw MeetingTranscriptionJob.JobError.cancelled
    }
    await Self.transcribeAgainOnceOffered(original, meetingID: id)
    await Self.eventually("original rerun started") { firstPass.parked }
    try #require(initial.store.load(id: id).state == .processing)
    let resumed = try Harness(copying: initial.root)
    original.prepareForTermination()
    firstPass.open()

    let automaticPass = Gate()
    defer { automaticPass.open() }
    resumed.historyFiles[prior.id] = prior
    resumed.jobBehavior = { _ in
      await automaticPass.wait()
      throw MeetingTranscriptionJob.JobError.cancelled
    }
    let firstRelaunch = resumed.coordinator
    firstRelaunch.launch()
    await Self.eventually("automatic retry started") { automaticPass.parked }
    try #require(resumed.store.load(id: id).state == .processing)
    let exhausted = try Harness(copying: resumed.root)
    firstRelaunch.prepareForTermination()
    automaticPass.open()

    exhausted.historyFiles[prior.id] = prior
    exhausted.jobBehavior = { _ in Self.result(text: "replacement transcript") }
    let secondRelaunch = exhausted.coordinator
    secondRelaunch.launch()
    // On the parent, an unexpected additional automatic pass finishes and becomes ready.
    // Both outcomes reach this same settled signal, so the state assertion detects the bug.
    await Self.eventually("manual retry available after launch") {
      secondRelaunch.canTranscribeAgain(id) && !secondRelaunch.hasFinalPassWork
    }
    let failed = try exhausted.store.load(id: id)
    try #require(failed.state == .failed, "a second automatic retry must not run")
    #expect(exhausted.jobs.isEmpty)
    #expect(failed.audioKept)
    #expect(try exhausted.store.segmentFiles(meeting: id).map { try Data(contentsOf: $0.url) } == audio)
    let previousRow = try #require(exhausted.historyFiles[failed.transcriptID])
    let previousProjection = MeetingHistoryPresentation.project(
      previousRow, info: MeetingHistoryInfo.paired(with: failed), showEcho: true)
    #expect(MeetingHistoryPresentation.previewText(previousProjection).contains(prior.text))
    #expect(secondRelaunch.playbackSource(meetingID: id) != nil)

    // A capture that was interrupted can still have only its recording checkpoint on disk.
    // In that case the same failure offers Retry but must never advertise partial playback.
    let interrupted = try Harness(copying: exhausted.root)
    var checkpoint = failed
    checkpoint.wasInterrupted = true
    try interrupted.store.save(checkpoint)
    let interruptedLaunch = interrupted.coordinator
    interruptedLaunch.launch()
    await Self.eventually("interrupted recording can be transcribed again") {
      interruptedLaunch.canTranscribeAgain(id)
    }
    #expect(interruptedLaunch.playbackSource(meetingID: id) == nil)

    await Self.transcribeAgainOnceOffered(secondRelaunch, meetingID: id)
    await Self.livePassFinished(secondRelaunch, id, replacing: priorGeneration)
    let replacement = try #require(exhausted.saved.first)
    #expect(replacement.id == prior.id)
    #expect(replacement.text == "replacement transcript")
    #expect(replacement.meetingTranscriptAttemptID != priorGeneration)
  }

  @Test("a meeting written by a newer build is listed but never recovered or rewritten")
  func newerFormatIsRefused() async throws {
    let harness = try Harness()
    let id = UUID()
    let folder = harness.store.folder(for: id)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let json = """
      {"formatVersion":99,"id":"\(id.uuidString)","createdAt":"2026-10-21T10:00:00.000Z",\
      "state":"recording","futureField":true}
      """
    try Data(json.utf8).write(to: harness.store.recordURL(for: id))
    try MeetingAudioFixture.writeSegment(
      in: folder, index: 1, startMs: 0, frames: 8_000, partial: true)
    let before = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()

    let coordinator = harness.coordinator
    coordinator.launch()
    await Self.eventually("listed") { coordinator.newerFormatMeetings.map(\.id) == [id] }
    #expect(coordinator.meetings.isEmpty)
    #expect(try Data(contentsOf: harness.store.recordURL(for: id)) == Data(json.utf8))
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == before)
    #expect(harness.jobs.isEmpty)
  }

  @Test("a meeting delete reports whether it finished, so History can say when it did not (#4079)")
  func deleteReportsItsOutcome() async throws {
    struct RowRemovalFailed: Error {}
    let harness = try Harness()
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try harness.store.create(record)
    record.state = .ready
    try harness.store.save(record)
    let coordinator = harness.coordinator
    coordinator.launch()
    await Self.eventually("listed") { coordinator.record(id: record.id) != nil }

    // The History row cannot be removed: the deletion does not finish now.
    harness.removeError = RowRemovalFailed()
    #expect(await coordinator.delete(meetingID: record.id) == false)
    #expect(try harness.store.load(id: record.id).deletionRequested, "the mark stays for launch")

    // It can now: the same delete finishes and reports so.
    harness.removeError = nil
    #expect(await coordinator.delete(meetingID: record.id))
    #expect(harness.removedRows == [record.transcriptID])
  }

  /// #4075 S1: the History row removal is awaited now. While it waits, EnviousMeet still owns
  /// the deletion: quit keeps the durable mark for the next launch, a second delete (Delete
  /// All's late success) is accepted without a second removal, and the folder goes only after.
  @Test("a meeting delete waiting on History keeps its mark through quit and a second delete")
  func deleteWaitingOnHistoryKeepsOwnership() async throws {
    let harness = try Harness()
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try harness.store.create(record)
    record.state = .ready
    try harness.store.save(record)
    let coordinator = harness.coordinator
    coordinator.launch()
    await Self.eventually("listed") { coordinator.record(id: record.id) != nil }
    let gate = Gate()
    harness.removeGate = gate
    defer { gate.open() }
    let delete = Task { @MainActor in await coordinator.delete(meetingID: record.id) }
    await Self.eventually("removal held") { gate.parked }
    #expect(try harness.store.load(id: record.id).deletionRequested, "the mark is down first")
    #expect(coordinator.record(id: record.id) != nil, "the meeting stays until its folder goes")
    #expect(await coordinator.delete(meetingID: record.id), "a second delete is accepted")
    coordinator.prepareForTermination()
    #expect(try harness.store.load(id: record.id).deletionRequested, "quit keeps the mark")
    gate.open()
    #expect(await delete.value)
    #expect(harness.removedRows == [record.transcriptID], "the row was removed once")
    #expect(FileManager.default.fileExists(atPath: harness.store.folder(for: record.id).path) == false)
  }

  /// #4075 S1: an orphan's rows are taken once after the folder check; a row that appears
  /// while the removal waits is not part of that deletion.
  @Test("an orphan delete removes the rows it captured, not ones that arrive while it waits")
  func orphanDeleteRemovesItsCapturedRows() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    coordinator.launch()
    let orphan = UUID()
    let first = UUID()
    let late = UUID()
    harness.meetingRows[orphan] = [first]
    let gate = Gate()
    harness.removeGate = gate
    defer { gate.open() }
    let delete = Task { @MainActor in await coordinator.deleteOrphan(meetingID: orphan) }
    await Self.eventually("removal held") { gate.parked }
    harness.meetingRows[orphan] = [first, late]
    gate.open()
    #expect(await delete.value)
    #expect(harness.removedRows == [first])
  }

  @Test("damaged audio fails the meeting visibly instead of reading as silence")
  func unreadableAudioFails() async throws {
    let harness = try Harness()
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try harness.store.create(record)
    record.state = .queued
    try harness.store.save(record)
    let name = MeetingSegmentNaming.fileName(
      track: .microphone, index: 1, startMs: 0, partial: false)
    try Data(repeating: 7, count: 4_096).write(
      to: harness.store.folder(for: record.id).appendingPathComponent(name))

    let coordinator = harness.coordinator
    coordinator.launch()
    await Self.eventually("failed") { coordinator.record(id: record.id)?.state == .failed }
    #expect(try harness.store.load(id: record.id).failureCode == "audio_unreadable")
    #expect(harness.jobs.isEmpty)
    #expect(
      harness.logs.contains {
        $0.hasPrefix("meeting recovery problem") || $0.hasPrefix("meeting track problem")
      })
    // The damaged file is kept as evidence.
    #expect(
      FileManager.default.fileExists(
        atPath: harness.store.folder(for: record.id).appendingPathComponent(name).path))
  }

  // MARK: - Quit

  @Test("quit while recording stops capture with one deadline and saves interrupted")
  func quitWhileRecording() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    let deadline = DispatchTime.now() + 1
    coordinator.prepareForTermination(deadline: deadline)

    #expect(harness.recorders.first?.quitDeadline == deadline)
    #expect(harness.activitiesBegun == harness.activitiesEnded)
    let record = try harness.store.load(id: meetingID)
    #expect(record.state == .interrupted)
    #expect(record.wasInterrupted == true)
    // Closed to new work.
    await coordinator.start(from: .history)
    #expect(harness.recorders.count == 1)
    #expect(harness.jobs.isEmpty)
  }

  @Test("quit while still starting reaches the recorder and never leaves it running")
  func quitDuringStart() async throws {
    let harness = try Harness()
    harness.recorderStart = .hold
    let coordinator = harness.coordinator
    let starting = Task { await coordinator.start(from: .history) }
    await Self.eventually("start parked") { harness.recorders.first?.startParked == true }
    coordinator.prepareForTermination(deadline: .now() + 1)
    await starting.value
    #expect(harness.recorders.first?.quitDeadline != nil)
    let meetingID = try #require(harness.recorders.first).configuration.meetingID
    #expect(try harness.store.load(id: meetingID).state == .interrupted)
    #expect(harness.activitiesBegun == 0)
  }

  @Test("quit during a pass cancels it and leaves a ready meeting ready")
  func quitDuringPass() async throws {
    let harness = try Harness()
    let gate = Gate()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let first = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") { coordinator.record(id: first)?.state == .ready }

    harness.jobBehavior = { _ in
      await gate.wait()
      throw MeetingTranscriptionJob.JobError.cancelled
    }
    await coordinator.start(from: .history)
    await coordinator.stop(reason: .user)
    await Self.eventually("second pass parked") { gate.parked }
    coordinator.prepareForTermination()
    #expect(harness.jobs.last?.cancelled == true)
    gate.open()
    #expect(try harness.store.load(id: first).state == .ready)
    // The second stays processing on disk; the next launch queues it again.
    let second = try #require(harness.coordinator.meetings.first { $0.id != first }).id
    #expect(try harness.store.load(id: second).state == .processing)
  }

  @Test("quit while a Stop is still closing the files takes over, and the Stop writes nothing")
  func quitDuringStop() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    let closing = Gate()
    try #require(harness.recorders.first).stopGate = closing
    let stopping = Task { await coordinator.stop(reason: .user) }
    await Self.eventually("stopping") { closing.parked }
    let deadline = DispatchTime.now() + 1
    coordinator.prepareForTermination(deadline: deadline)
    #expect(harness.recorders.first?.quitDeadline == deadline)
    #expect(try harness.store.load(id: meetingID).state == .interrupted)
    #expect(harness.activitiesBegun == harness.activitiesEnded)
    closing.open()
    await stopping.value
    #expect(try harness.store.load(id: meetingID).state == .interrupted)
    #expect(harness.jobs.isEmpty)
  }

  @Test("a damaged file between readable ones becomes a known gap, and stays on disk")
  func damagedFileBecomesGap() async throws {
    let harness = try Harness()
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try harness.store.create(record)
    record.state = .queued
    try harness.store.save(record)
    let folder = harness.store.folder(for: record.id)
    try MeetingAudioFixture.writeSegment(in: folder, index: 1, startMs: 0, frames: 16_000)
    let damagedName = MeetingSegmentNaming.fileName(
      track: .microphone, index: 2, startMs: 60_000, partial: false)
    try Data(repeating: 7, count: 4_096).write(to: folder.appendingPathComponent(damagedName))
    try MeetingAudioFixture.writeSegment(in: folder, index: 3, startMs: 90_000, frames: 16_000)

    let coordinator = harness.coordinator
    coordinator.launch()
    await Self.eventually("ready") { coordinator.record(id: record.id)?.state == .ready }
    #expect(
      harness.jobs.first?.receivedMissingAudio == [
        .microphone: [.init(startMs: 60_000, endMs: 90_000)]
      ])
    let saved = try harness.store.load(id: record.id)
    #expect(saved.failureCode == "audio_damaged")
    #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(damagedName).path))
  }

  @Test("#4355: a complete cleaned microphone set with its provenance is the copy the pass reads; a damaged twin reads raw, with no gap")
  func passReadsTheChosenMicrophoneCopy() async throws {
    let provenance = MeetingEchoProvenance(library: "ew-4355.3", configuration: "aec3-16k-mono")
    for damageTwin in [false, true] {
      let harness = try Harness()
      var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
      record.echoProvenance = provenance
      try harness.store.create(record)
      record.state = .queued
      try harness.store.save(record)
      let folder = harness.store.folder(for: record.id)
      for index in 1...2 {
        try MeetingAudioFixture.writeSegment(
          in: folder, index: index, startMs: (index - 1) * 1_000, frames: 16_000, seed: 1)
        try MeetingAudioFixture.writeSegment(
          in: folder, variant: .cleaned, index: index, startMs: (index - 1) * 1_000,
          frames: 16_000, seed: 2)
      }
      // The writer's proof that the cleaned copy finished whole.
      let twins = (1...2).map { index in
        MeetingSegmentInfo(
          index: index,
          fileName: MeetingSegmentNaming.fileName(
            track: .microphone, variant: .cleaned, index: index, startMs: (index - 1) * 1_000,
            partial: false),
          startMs: (index - 1) * 1_000, frameCount: 16_000)
      }
      try JSONEncoder().encode(MeetingCleanedProof(segments: twins)).write(
        to: folder.appendingPathComponent(MeetingSegmentNaming.cleanedProofName(first: 1, last: 2)))
      if damageTwin {
        let twin = MeetingSegmentNaming.fileName(
          track: .microphone, variant: .cleaned, index: 2, startMs: 1_000, partial: false)
        try Data(repeating: 7, count: 4_096).write(to: folder.appendingPathComponent(twin))
      }

      let coordinator = harness.coordinator
      coordinator.launch()
      await Self.eventually("ready") { coordinator.record(id: record.id)?.state == .ready }
      let job = try #require(harness.jobs.first)
      let names = (job.receivedTracks[.microphone]?.segments ?? []).map(\.url.lastPathComponent)
      #expect(names.count == 2)
      if damageTwin {
        #expect(job.receivedMicrophoneCopies == [.raw(provenance)])
        #expect(names.allSatisfy { $0.hasPrefix("mic-") })
        // The damaged copy is only a derivative: no gap, no damaged-audio mark.
        #expect(job.receivedMissingAudio.isEmpty)
        #expect(try harness.store.load(id: record.id).failureCode == nil)
      } else {
        #expect(job.receivedMicrophoneCopies == [.cleaned(provenance)])
        #expect(names.allSatisfy { $0.hasPrefix(MeetingSegmentNaming.cleanedMicrophoneStem + "-") })
      }
      // The saved inventory is the raw recording, whichever copy the pass read.
      let saved = try harness.store.load(id: record.id)
      #expect((saved.segments[.microphone] ?? []).map(\.fileName).allSatisfy { $0.hasPrefix("mic-") })
    }
  }

  @Test("deleting during a slow History save waits for it; ready is never written")
  func deleteDuringDurableSave() async throws {
    let harness = try Harness()
    let saving = Gate()
    harness.saveGate = saving
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let record = try onlyMeeting(harness)
    await coordinator.stop(reason: .user)
    await Self.eventually("save in flight") { saving.parked }
    // The main actor is free during the write: this test body runs.
    #expect(coordinator.isWorkInFlight)
    let deletion = Task { await coordinator.delete(meetingID: record.id) }
    await Self.eventually("marked") { coordinator.record(id: record.id)?.deletionRequested == true }
    #expect(harness.removedRows.isEmpty)
    saving.open()
    await deletion.value
    #expect(harness.removedRows == [record.transcriptID])
    #expect(FileManager.default.fileExists(atPath: harness.store.folder(for: record.id).path) == false)
  }

  #if DEBUG
  /// #4075 S1, #3973 C2: quit while the meeting's durable History write is held at the real
  /// History boundary. The transcript is already committed (ready, with its receipt); the audio
  /// stays. A launch on a COPY of those files publishes the committed row from the receipt,
  /// without transcribing again, and the original run's held write, released afterwards,
  /// changes nothing in the copy.
  @Test("quit during an unacknowledged History write leaves the committed row for the next launch to publish")
  func quitDuringHistoryCommitRecoversAtLaunch() async throws {
    let harness = try Harness()
    let historyDir = TestTemporaryDirectory.url
      .appendingPathComponent("ew-4075-meeting-history-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: historyDir) }
    let history = TranscriptCoordinator(store: TranscriptStore(directory: historyDir))
    harness.history = history
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    let released = OSAllocatedUnfairLock<Bool?>(initialState: nil)
    history.transactionExecutorForTesting.durableWriteWillStartForTesting = {
      entered.signal()
      // deadline-fallback: bound a missing release; a timeout fails the test below
      let outcome = release.wait(timeout: .now() + 10)
      released.withLock { $0 = outcome == .success }
    }
    harness.jobBehavior = { access in
      try await #require(access).save(Self.checkpoint(try #require(access).meetingID))
      return Self.result()
    }
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let record = try onlyMeeting(harness)
    await coordinator.stop(reason: .user)
    // MainActor must stay free here; this blocking waiter runs independently. Task inherits
    // MainActor, a task group does not offload blocking work, and an @concurrent helper is
    // unnecessary for one wait.
    try #require(
      await Task.detached { Self.waitBlocking(entered) == .success }.value,
      "the durable History write never started")
    coordinator.prepareForTermination()
    let onDisk = try harness.store.load(id: record.id)
    #expect(onDisk.state == .ready, "committed before History is written")
    guard case .receipt(let receipt) = harness.store.loadTranscriptReplacement(meeting: record.id)
    else {
      Issue.record("the commit receipt is missing")
      return
    }
    #expect(onDisk.committedTranscriptGeneration == receipt.candidate.generation)
    #expect(try harness.store.segmentFiles(meeting: record.id).isEmpty == false, "the audio went")
    #expect(harness.saved.isEmpty)

    // The next launch, on a copy of the files as quit left them, publishes the committed row.
    let recovered = try Harness(copying: harness.root)
    let relaunched = recovered.coordinator
    relaunched.launch()
    await Self.eventually("published after launch") { recovered.saved.count == 1 }
    #expect(recovered.saved.map(\.meetingID) == [record.id])
    #expect(recovered.saved.first?.meetingTranscriptAttemptID == receipt.candidate.generation)
    #expect(recovered.jobs.isEmpty, "nothing was transcribed again")

    // The original run's write now finishes in its own History; the copy is untouched.
    release.signal()
    try #require(
      await settleUntilObserved { history.hasRow(id: record.transcriptID) },
      "the original durable write never settled")
    #expect(released.withLock { $0 } == true, "the held write was released by its timeout")
    #expect(recovered.saved.map(\.meetingID) == [record.id], "the original run wrote into the copy")
    #expect(try recovered.store.load(id: record.id).state == .ready)
  }
  #endif

  /// #4075 S1: an orphan delete whose awaited row removal fails says so, and the same delete
  /// succeeds once the removal can.
  @Test("an orphan delete reports a failed row removal, and succeeds once it can")
  func orphanDeleteRevalidatesAndReportsFailure() async throws {
    struct RowRemovalFailed: Error {}
    let harness = try Harness()
    let coordinator = harness.coordinator
    coordinator.launch()
    let orphan = UUID()
    harness.meetingRows[orphan] = [UUID()]
    harness.removeError = RowRemovalFailed()
    #expect(await coordinator.deleteOrphan(meetingID: orphan) == false)
    #expect(harness.removedRows.isEmpty)
    harness.removeError = nil
    #expect(await coordinator.deleteOrphan(meetingID: orphan))
    #expect(harness.removedRows.count == 1)
  }

  @Test("the relaunch predicate counts recovery reads and checkpoint writes, not queued work")
  func relaunchPredicateCountsFileWork() async throws {
    let harness = try Harness()
    let recovery = DispatchSemaphore(value: 0)
    harness.recoveryHold = recovery
    let checkpoint = DispatchSemaphore(value: 0)
    harness.checkpointHold = checkpoint
    harness.jobBehavior = { access in
      try await #require(access).save(Self.checkpoint(try #require(access).meetingID))
      return Self.result()
    }
    let coordinator = harness.coordinator
    let busy = AppRelauncher.backgroundWork(
      isRecovering: { false }, isMinting: { false }, meetings: coordinator)
    #expect(busy() == false)
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    // Recovery is held on its worker thread. The claim (`processing`) comes before the read is
    // counted, so the wait is on the read itself (#4031).
    let recoverySignal = harness.recoveryEntered
    let recovering = await Task.detached { Self.waitBlocking(recoverySignal) }.value
    #expect(recovering == .success)
    #expect(busy())
    // #4799: playback stays available, but Save audio is refused while recovery may still
    // rebuild the inventory.
    #expect(coordinator.playbackSource(meetingID: meetingID) != nil)
    #expect(coordinator.audioExportSnapshot(meetingID: meetingID) == nil)
    recovery.signal()
    // The checkpoint write is held next.
    let enteredSignal = harness.checkpointEntered
    let entered = await Task.detached { Self.waitBlocking(enteredSignal) }.value
    #expect(entered == .success)
    #expect(busy())
    checkpoint.signal()
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    #expect(busy() == false)
  }

  @Test("an old Start's failure cleanup never ends a newer Start")
  func failedStartCleanupLeavesNewStart() async throws {
    let harness = try Harness()
    let recovery = DispatchSemaphore(value: 0)
    harness.recoveryHold = recovery
    harness.recorderStart = .fail
    let coordinator = harness.coordinator
    let first = Task { await coordinator.start(from: .history) }
    // The failed start's inspection is held; the current state already ended.
    await Self.eventually("first failed") {
      coordinator.notice == .microphoneUnavailable && coordinator.phase == .idle
    }
    harness.recorderStart = .hold
    let second = Task { await coordinator.start(from: .history) }
    await Self.eventually("second parked") { harness.recorders.last?.startParked == true }
    for _ in 0..<10 { recovery.signal() }
    await first.value
    #expect(coordinator.phase == .starting, "the newer Start is untouched")
    let firstID = try #require(harness.recorders.first).configuration.meetingID
    await Self.eventually("first processed") { coordinator.record(id: firstID)?.state == .ready }
    await coordinator.stop(reason: .user)
    await second.value
    #expect(harness.recorders.last?.stopCalls == 1)
  }

  @Test("a History save that fails after a deletion began keeps the deletion mark")
  func failedSaveKeepsDeletionMark() async throws {
    let harness = try Harness()
    let saving = Gate()
    harness.saveGate = saving
    harness.saveError = CocoaError(.fileWriteOutOfSpace)
    harness.removeError = CocoaError(.fileWriteNoPermission)
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let record = try onlyMeeting(harness)
    await coordinator.stop(reason: .user)
    await Self.eventually("save in flight") { saving.parked }
    let deletion = Task { await coordinator.delete(meetingID: record.id) }
    await Self.eventually("marked") { coordinator.record(id: record.id)?.deletionRequested == true }
    saving.open()
    await deletion.value
    await Self.drainMeetingFiles()
    // The row removal failed, so the folder stays, still marked for the next launch.
    let kept = try harness.store.load(id: record.id)
    #expect(kept.deletionRequested)
    #expect(kept.state != .failed)
  }

  @Test("a rename during a slow History save survives the ready write")
  func renameDuringSaveSurvives() async throws {
    let harness = try Harness()
    let saving = Gate()
    harness.saveGate = saving
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("save in flight") { saving.parked }
    await coordinator.rename(meetingID: meetingID, title: "Board sync")
    saving.open()
    // #4218: ready comes before the History save, so the rename is checked once the whole
    // commit (publication, receipt and checkpoint clears) has run.
    await Self.livePassFinished(coordinator, meetingID)
    let saved = try harness.store.load(id: meetingID)
    #expect(saved.title == "Board sync")
    #expect(saved.state == .ready)
  }

  @Test("#4012: a Start that low disk would refuse is known before a switch stops anything")
  func startWouldBeRefusedOnLowDisk() throws {
    let harness = try Harness()
    #expect(harness.coordinator.startWouldBeRefused() == false)
    harness.freeBytes = 1
    #expect(harness.coordinator.startWouldBeRefused())
  }

  @Test("#4012: a detected Start no longer wanted records nothing and leaves no meeting")
  func unwantedDetectedStartRecordsNothing() async throws {
    let harness = try Harness()
    harness.detectedWanted = false
    let coordinator = harness.coordinator
    let outcome = await coordinator.start(from: .detected, callApp: .zoom)
    #expect(outcome == .superseded(meetingID: nil))
    #expect(harness.recorders.isEmpty)
    #expect(coordinator.phase == .idle)
    #expect(try harness.store.loadAll().isEmpty)
    // A manual Start is never asked.
    #expect(await coordinator.start(from: .history) != .superseded(meetingID: nil))
  }

  @Test("#4012: a detected Start whose check finishes after a Stop and a newer Start leaves that recording")
  func lateCheckLeavesNewerRecording() async throws {
    let harness = try Harness()
    let gate = Gate()
    harness.detectedGate = gate
    harness.detectedWanted = false
    let coordinator = harness.coordinator
    let detected = Task { await coordinator.start(from: .detected, callApp: .zoom) }
    await Self.eventually("check parked") { gate.parked }
    await coordinator.stop(reason: .user)
    harness.detectedGate = nil
    #expect(await coordinator.start(from: .history) != .superseded(meetingID: nil))
    guard case .recording(let newer, _) = coordinator.phase else {
      Issue.record("the manual Start did not record")
      return
    }
    gate.open()
    #expect(await detected.value == .superseded(meetingID: nil))
    guard case .recording(let still, _) = coordinator.phase else {
      Issue.record("the newer recording was stopped")
      return
    }
    #expect(still == newer)
  }

  @Test("#4012: a detected Start withdrawn while capture started keeps no meeting")
  func withdrawnAfterCaptureKeepsNothing() async throws {
    let harness = try Harness()
    // Wanted after the calendar wait and the folder, withdrawn once capture began.
    harness.detectedAnswers = [true, true, false]
    let coordinator = harness.coordinator
    let outcome = await coordinator.start(from: .detected, callApp: .zoom)
    #expect(outcome == .superseded(meetingID: nil))
    #expect(coordinator.phase == .idle)
    await Self.eventually("removed") { (try? harness.store.loadAll().isEmpty) == true }
  }

  @Test("#4012: an AI title names an unnamed meeting and never replaces a name")
  func aiTitleNamesOnlyUnnamed() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.livePassFinished(coordinator, meetingID)
    await coordinator.assignAITitle(meetingID: meetingID, title: "Launch plan")
    #expect(try harness.store.load(id: meetingID).title == "Launch plan")
    await coordinator.rename(meetingID: meetingID, title: "Board sync")
    await coordinator.assignAITitle(meetingID: meetingID, title: "Something else")
    #expect(try harness.store.load(id: meetingID).title == "Board sync")
  }

  @Test("a damaged last file has an unknown end; readable overlap is not called missing")
  func missingAudioBounds() async throws {
    let harness = try Harness()
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try harness.store.create(record)
    record.state = .queued
    try harness.store.save(record)
    let folder = harness.store.folder(for: record.id)
    func junk(_ index: Int, _ startMs: Int) throws {
      let name = MeetingSegmentNaming.fileName(
        track: .microphone, index: index, startMs: startMs, partial: false)
      try Data(repeating: 7, count: 4_096).write(to: folder.appendingPathComponent(name))
    }
    try MeetingAudioFixture.writeSegment(in: folder, index: 1, startMs: 0, frames: 16_000)
    // Readable 50 s to 70 s overlaps the damaged file that starts at 60 s.
    try MeetingAudioFixture.writeSegment(in: folder, index: 2, startMs: 50_000, frames: 320_000)
    try junk(3, 60_000)
    try MeetingAudioFixture.writeSegment(in: folder, index: 4, startMs: 90_000, frames: 16_000)
    try junk(5, 120_000)

    let coordinator = harness.coordinator
    coordinator.launch()
    await Self.eventually("ready") { coordinator.record(id: record.id)?.state == .ready }
    #expect(
      harness.jobs.first?.receivedMissingAudio == [
        .microphone: [.init(startMs: 70_000, endMs: 90_000), .init(startMs: 120_000, endMs: nil)]
      ])
  }

  @Test("a slow meeting write at a segment close leaves the main actor free")
  func segmentWriteOffMain() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    let recorder = try #require(harness.recorders.first)
    harness.writeGate.arm()
    recorder.onSegment(
      .microphone, MeetingSegmentInfo(index: 1, fileName: "mic-00001-s000000000.caf", startMs: 0, frameCount: 16_000))
    let gate = harness.writeGate
    // From a worker thread: once the write is held, the main actor must still run a job within
    // 2 s; the write is released either way, so a blocked main actor fails instead of hanging.
    let mainRanWhileHeld = await Task.detached { Self.mainActorAnswers(whileHolding: gate) }.value
    #expect(mainRanWhileHeld)
    #expect(coordinator.isRecording)
    await Self.drainMeetingFiles()
    #expect(try harness.store.load(id: meetingID).segments[.microphone]?.count == 1)
    // The live copy updates when the write's answer reaches the main actor, which can be just
    // after the queue drained.
    await Self.eventually("published") {
      coordinator.record(id: meetingID)?.segments[.microphone]?.count == 1
    }
    await coordinator.stop(reason: .user)
  }

  @Test("ready is shown only once its write succeeded; a pending write blocks a relaunch")
  func readyWaitsForItsWrite() async throws {
    let harness = try Harness()
    let gate = harness.writeGate
    // The pass arms the gate as it ends, so the next write (the ready write) is held.
    harness.jobBehavior = { _ in
      gate.arm()
      return Self.result()
    }
    let coordinator = harness.coordinator
    let busy = AppRelauncher.backgroundWork(
      isRecovering: { false }, isMinting: { false }, meetings: coordinator)
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    #expect(coordinator.record(id: meetingID)?.state == .processing)
    #expect(busy())
    gate.release.signal()
    #expect(gate.timedOut.withLock { $0 } == false, "a held write waited out its bound")
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    #expect(try harness.store.load(id: meetingID).state == .ready)
  }

  @Test("failed writes, one after another, leave the shown meeting equal to the disk")
  func failedWritesMatchDisk() async throws {
    let harness = try Harness()
    let gate = harness.writeGate
    harness.jobBehavior = { access in
      try await #require(access).save(Self.checkpoint(try #require(access).meetingID))
      // The ready write fails, then the rename after it.
      gate.failNext(2)
      return Self.result()
    }
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready write failed") {
      coordinator.notice == .storageFailed && coordinator.processing == nil
    }
    #expect(
      await coordinator.rename(meetingID: meetingID, title: "Lost") == false,
      "a failed write reports it, so the title editor keeps the edit (#3147 PR4)")
    let disk = try harness.store.load(id: meetingID)
    #expect(coordinator.record(id: meetingID) == disk)
    #expect(disk.state == .processing)
    #expect(disk.title == nil)
    // Progress kept: the ready write never landed.
    #expect(FileManager.default.fileExists(atPath: harness.checkpointURL(meetingID).path))
    // The next change is built on what is durable, not on either failed copy.
    #expect(await coordinator.rename(meetingID: meetingID, title: "Kept"))
    let after = try harness.store.load(id: meetingID)
    #expect(after.title == "Kept")
    #expect(after.state == .processing)
    #expect(coordinator.record(id: meetingID) == after)

    // No pass owns it any more (#4008): it needs attention and Transcribe again recovers it.
    #expect(
      MeetingsPresentation.status(after, processingID: coordinator.processing?.meetingID)
        == .needsAttention)
    #expect(coordinator.canTranscribeAgain(meetingID))
    #expect(harness.ended.isEmpty, "the stalled attempt has not ended")
    let resumed = CheckpointSeen()
    harness.jobBehavior = { access in
      resumed.meetingID = await access?.load()?.key.meetingID
      return Self.result()
    }
    #expect(await coordinator.transcribeAgain(meetingID: meetingID, engine: .parakeet))
    await Self.eventually("ready after Transcribe again") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    #expect(resumed.meetingID == meetingID, "the retained progress was loaded")
    #expect(!FileManager.default.fileExists(atPath: harness.checkpointURL(meetingID).path))
    #expect(harness.ended.count == 1, "one row for the attempt the stall interrupted")
    #expect(harness.ended.first?.entryPoint == .history, "its start facts are kept")
  }

  @MainActor
  final class CheckpointSeen {
    var meetingID: UUID?
  }

  /// A meeting whose end could not be saved: the inventory save (the second `.processing`
  /// write) fails, so the pass stops while the meeting is saved as processing.
  private func stalledByInventorySave(_ harness: Harness) async throws -> UUID {
    let writes = OSAllocatedUnfairLock(initialState: 0)
    harness.writeGate.failWrites { record in
      guard record.state == .processing else { return false }
      return writes.withLock {
        $0 += 1
        return $0 == 2
      }
    }
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("stalled") {
      coordinator.notice == .storageFailed && coordinator.processing == nil
        && !coordinator.hasFinalPassWork
    }
    #expect(try harness.store.load(id: meetingID).state == .processing)
    #expect(harness.jobs.isEmpty, "the pass stopped before its job")
    return meetingID
  }

  @Test("a pass whose inventory save failed is recovered by Transcribe again")
  func inventorySaveStallRecovers() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    let meetingID = try await stalledByInventorySave(harness)
    #expect(coordinator.canTranscribeAgain(meetingID))
    #expect(await coordinator.transcribeAgain(meetingID: meetingID, engine: .parakeet))
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    #expect(harness.ended.count == 1)
  }

  @Test("a Transcribe again whose save fails is refused and still offered; the next one runs")
  func failedRetrySaveStaysOffered() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    let meetingID = try await stalledByInventorySave(harness)
    harness.writeGate.failNext(1)
    #expect(await coordinator.transcribeAgain(meetingID: meetingID, engine: .parakeet) == false)
    #expect(coordinator.record(id: meetingID)?.state == .processing)
    #expect(coordinator.canTranscribeAgain(meetingID), "the live copy rolled back: still offered")
    #expect(await coordinator.transcribeAgain(meetingID: meetingID, engine: .parakeet))
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    #expect(harness.ended.count == 1, "still one attempt")
    // An ended failure retried starts a new attempt (contrast): one more row.
    harness.jobBehavior = { _ in throw MeetingTranscriptionJob.JobError.engineUnavailable("test") }
    #expect(await coordinator.transcribeAgain(meetingID: meetingID, engine: .parakeet))
    await Self.eventually("failed") {
      coordinator.record(id: meetingID)?.state == .failed && coordinator.processing == nil
    }
    #expect(harness.ended.count == 2)
  }

  @Test("a meeting left queued by a failed first save is offered and recovered by Transcribe again")
  func queuedAfterFailedClaimRecovers() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    let writes = OSAllocatedUnfairLock(initialState: 0)
    harness.writeGate.failWrites { record in
      guard record.state == .processing else { return false }
      return writes.withLock {
        $0 += 1
        return $0 == 1
      }
    }
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("queue ended without it") {
      coordinator.processing == nil && !coordinator.hasFinalPassWork
    }
    #expect(coordinator.record(id: meetingID)?.state == .queued)
    #expect(coordinator.queueWaitsForSpace == false)
    #expect(coordinator.canTranscribeAgain(meetingID), "no queue will take it: offered")
    #expect(await coordinator.transcribeAgain(meetingID: meetingID, engine: .parakeet))
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
  }

  @Test("a stalled meeting marked by Delete All is not offered and Transcribe again refuses it")
  func deleteAllMarkRefusesRetry() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    let meetingID = try await stalledByInventorySave(harness)
    #expect(await coordinator.deleteForHistoryDeleteAll(meetingIDs: [meetingID]))
    #expect(coordinator.canTranscribeAgain(meetingID) == false)
    #expect(await coordinator.transcribeAgain(meetingID: meetingID, engine: .parakeet) == false)
    await Self.eventually("deleted") { coordinator.record(id: meetingID) == nil }
    #expect(harness.jobs.isEmpty)
  }

  @Test("Delete audio during Transcribe again's save wins: no pass, no reopened attempt")
  func deleteAudioDuringRetrySave() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    let meetingID = try await stalledByInventorySave(harness)
    let gate = harness.writeGate
    gate.holdNext { $0.id == meetingID && $0.state == .queued }
    let retrying = Task { await coordinator.transcribeAgain(meetingID: meetingID, engine: .parakeet) }
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    let removing = Task { await coordinator.deleteAudio(meetingID: meetingID) }
    await MeetingWorkAdmission.waitUntil { !coordinator.canTranscribeAgain(meetingID) }
    gate.release.signal()
    #expect(await retrying.value == false)
    await removing.value
    #expect(gate.timedOut.withLock { $0 } == false, "a held write waited out its bound")
    let record = try harness.store.load(id: meetingID)
    #expect(record.audioKept == false)
    #expect(record.state == .failed)
    #expect(harness.jobs.isEmpty)
  }

  @Test("Transcribe again during a running drain gets its turn in that drain")
  func retryDuringDrainRunsInThatDrain() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    // Two meetings wait for space; A is older, so the drain takes it first.
    await coordinator.start(from: .history)
    let first = try onlyMeeting(harness).id
    harness.freeBytes = 10
    await coordinator.stop(reason: .user)
    harness.freeBytes = 50_000_000_000
    await coordinator.start(from: .history)
    let second = try #require(coordinator.meetings.first { $0.id != first }?.id)
    harness.freeBytes = 10
    await coordinator.stop(reason: .user)
    await Self.eventually("both wait") {
      coordinator.queueWaitsForSpace && coordinator.record(id: second)?.state == .queued
    }
    // First pass: its ready write fails (stall). Second pass: parks. Third: runs normally.
    let parked = Gate()
    let runs = OSAllocatedUnfairLock(initialState: 0)
    let gate = harness.writeGate
    harness.jobBehavior = { _ in
      switch runs.withLock({ value -> Int in
        value += 1
        return value
      }) {
      case 1: gate.failNext(1)
      case 2: await parked.wait()
      default: break
      }
      return Self.result()
    }
    harness.freeBytes = 50_000_000_000
    #expect(await coordinator.transcribeAgain(meetingID: first, engine: .parakeet))
    await Self.eventually("second parked, first stalled") {
      parked.parked && coordinator.record(id: first)?.state == .processing
        && coordinator.processing?.meetingID == second
    }
    #expect(coordinator.canTranscribeAgain(first))
    #expect(await coordinator.transcribeAgain(meetingID: first, engine: .parakeet))
    parked.open()
    await Self.eventually("both ready") {
      coordinator.record(id: first)?.state == .ready
        && coordinator.record(id: second)?.state == .ready && !coordinator.hasFinalPassWork
    }
    #expect(runs.withLock { $0 } == 3)
  }

  @Test("Transcribe again during launch recovery waits for it and never runs a second pass")
  func retryWaitsForLaunchRecovery() async throws {
    let harness = try Harness()
    var crashed = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try harness.store.create(crashed)
    try MeetingAudioFixture.writeSegment(
      in: harness.store.folder(for: crashed.id), track: .microphone, index: 1, startMs: 0,
      frames: 16_000)
    crashed.state = .processing
    try harness.store.save(crashed)
    let crashedID = crashed.id
    let gate = harness.writeGate
    gate.holdNext { $0.id == crashedID && $0.state == .queued }
    let coordinator = harness.coordinator
    coordinator.launch()
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    #expect(coordinator.canTranscribeAgain(crashed.id) == false, "not while launch recovery runs")
    let retrying = Task { await coordinator.transcribeAgain(meetingID: crashed.id, engine: .parakeet) }
    gate.release.signal()
    let accepted = await retrying.value
    #expect(gate.timedOut.withLock { $0 } == false, "a held write waited out its bound")
    await Self.eventually("ready") {
      coordinator.record(id: crashed.id)?.state == .ready && coordinator.processing == nil
    }
    #expect(accepted == false, "recovery had queued it already")
    #expect(harness.jobs.count == 1, "one pass")
  }

  @Test("held rename, audio removal and processing writes all block a relaunch")
  func pendingFileWorkBlocksRelaunch() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    let busy = AppRelauncher.backgroundWork(
      isRecovering: { false }, isMinting: { false }, meetings: coordinator)
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    let gate = harness.writeGate
    // The queued-state write of the Stop.
    gate.arm()
    let stopping = Task { await coordinator.stop(reason: .user) }
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    #expect(busy())
    gate.release.signal()
    #expect(gate.timedOut.withLock { $0 } == false, "a held write waited out its bound")
    await stopping.value
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    #expect(busy() == false)
    // A rename write.
    gate.arm()
    let renaming = Task { await coordinator.rename(meetingID: meetingID, title: "Sync") }
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    #expect(busy())
    gate.release.signal()
    #expect(gate.timedOut.withLock { $0 } == false, "a held write waited out its bound")
    await renaming.value
    #expect(busy() == false)
    // An audio removal waits behind a held write.
    gate.arm()
    let renamingAgain = Task { await coordinator.rename(meetingID: meetingID, title: "Sync 2") }
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    let removing = Task { await coordinator.deleteAudio(meetingID: meetingID) }
    #expect(busy())
    gate.release.signal()
    #expect(gate.timedOut.withLock { $0 } == false, "a held write waited out its bound")
    await renamingAgain.value
    await removing.value
    #expect(busy() == false)
    #expect(try harness.store.load(id: meetingID).audioKept == false)
  }

  @Test("quit never waits past its deadline behind a stalled meeting write")
  func quitBoundedByDeadline() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    let gate = harness.writeGate
    gate.arm()
    let renaming = Task { await coordinator.rename(meetingID: meetingID, title: "Stalled") }
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    let began = ContinuousClock.now
    coordinator.prepareForTermination(deadline: .now() + .milliseconds(200))
    #expect(ContinuousClock.now - began < .seconds(2))
    #expect(harness.activitiesBegun == harness.activitiesEnded)
    gate.release.signal()
    #expect(gate.timedOut.withLock { $0 } == false, "a held write waited out its bound")
    await renaming.value
    await Self.drainMeetingFiles()
    // The interrupted write never started by the deadline, so it was withdrawn: the disk keeps
    // its last durable `recording`, which launch recovery turns into interrupted, then queued.
    #expect(try harness.store.load(id: meetingID).state == .recording)
    #expect(coordinator.record(id: meetingID)?.state == .recording)
  }

  @Test("an older write's late acknowledgement never replaces a newer durable state")
  func outOfOrderAcknowledgements() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    let recorder = try #require(harness.recorders.first)
    let gate = harness.writeGate
    gate.arm()
    // Write A (a rename) is held on the worker.
    let renaming = Task { await coordinator.rename(meetingID: meetingID, title: "Older") }
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    // Released while quit runs on the main actor: A finishes first on disk, but its main-actor
    // acknowledgement can only run after quit's bounded write B answered.
    recorder.onStopForQuit = { gate.release.signal() }
    coordinator.prepareForTermination(deadline: .now() + 5)
    #expect(gate.timedOut.withLock { $0 } == false)
    #expect(coordinator.record(id: meetingID)?.state == .interrupted)
    // Before A's acknowledgement runs: a new change is built on B, not on A.
    await coordinator.rename(meetingID: meetingID, title: "Third")
    #expect(try harness.store.load(id: meetingID).state == .interrupted)
    #expect(try harness.store.load(id: meetingID).title == "Third")
    await renaming.value
    await Self.drainMeetingFiles()
    #expect(coordinator.record(id: meetingID)?.state == .interrupted)
    #expect(try harness.store.load(id: meetingID).state == .interrupted)
    #expect(try harness.store.load(id: meetingID).title == "Third")
    #expect(coordinator.record(id: meetingID)?.title == "Third")
  }

  #if DEBUG
  @Test("a bounded deletion mark that succeeds first survives an edit made before the older write answers")
  func boundedMarkSurvivesEdit() async throws {
    let harness = try Harness()
    harness.removeError = CocoaError(.fileWriteNoPermission)
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    let gate = harness.writeGate
    gate.arm()
    // A's answer is held explicitly until Delete All's newer mark has answered and the next
    // edit has landed (#4102): marking suspends now, so ordering cannot rest on a blocked main
    // actor. The mark and the edit never match this filter (the mark is a bounded write).
    let olderAnswer = Gate()
    defer { olderAnswer.open() }
    coordinator.writeWillAnswerForTesting = { record in
      if record.title == "Older" { await olderAnswer.wait() }
    }
    let renaming = Task { await coordinator.rename(meetingID: meetingID, title: "Older") }
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    gate.release.signal()
    await Self.eventually("A landed, its answer held") { olderAnswer.parked }
    #expect(await coordinator.deleteForHistoryDeleteAll(meetingIDs: [meetingID]))
    await coordinator.rename(meetingID: meetingID, title: "Edited")
    olderAnswer.open()
    await renaming.value
    await Self.drainMeetingFiles()
    let edits = gate.written.withLock { $0 }.filter { $0.title == "Edited" }
    #expect(edits.isEmpty == false)
    #expect(edits.allSatisfy { $0.deletionRequested }, "the edit kept the mark")
  }
  #endif

  @Test("a bounded write that never started is withdrawn: disk, shown state and the next change agree")
  func withdrawnBoundedWrite() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    let gate = harness.writeGate
    gate.arm()
    let renaming = Task { await coordinator.rename(meetingID: meetingID, title: "Before") }
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    // The mark queues behind the held rename and cannot start within its second.
    #expect(await coordinator.deleteForHistoryDeleteAll(meetingIDs: [meetingID]) == false)
    gate.release.signal()
    #expect(gate.timedOut.withLock { $0 } == false)
    await renaming.value
    await Self.drainMeetingFiles()
    #expect(try harness.store.load(id: meetingID).deletionRequested == false)
    #expect(coordinator.record(id: meetingID)?.deletionRequested == false)
    // The earlier rename landed after the withdrawal: the next change keeps it.
    await coordinator.deleteAudio(meetingID: meetingID)
    let disk = try harness.store.load(id: meetingID)
    #expect(disk.title == "Before")
    #expect(disk.audioKept == false)
    #expect(disk.deletionRequested == false)
    #expect(coordinator.record(id: meetingID) == disk)
  }

  @Test("a withdrawn newer write, then a failed earlier one: the change built next keeps neither")
  func withdrawnThenEarlierFailure() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    let gate = harness.writeGate
    gate.failWrites { $0.title == "Before" }
    gate.arm()
    let renaming = Task { await coordinator.rename(meetingID: meetingID, title: "Before") }
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    #expect(await coordinator.deleteForHistoryDeleteAll(meetingIDs: [meetingID]) == false)
    gate.release.signal()
    #expect(gate.timedOut.withLock { $0 } == false)
    await renaming.value
    await coordinator.deleteAudio(meetingID: meetingID)
    let disk = try harness.store.load(id: meetingID)
    #expect(disk.title == nil)
    #expect(disk.audioKept == false)
    #expect(disk.deletionRequested == false)
    #expect(coordinator.record(id: meetingID) == disk)
  }

  @Test("a failed newer write, then a failed earlier one: the change built next keeps neither")
  func failedNewerThenFailedEarlier() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    let recorder = try #require(harness.recorders.first)
    let gate = harness.writeGate
    gate.failWrites(inState: .interrupted)
    gate.failWrites { $0.title == "Before" }
    gate.arm()
    let renaming = Task { await coordinator.rename(meetingID: meetingID, title: "Before") }
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    recorder.onStopForQuit = { gate.release.signal() }
    coordinator.prepareForTermination(deadline: .now() + 5)
    #expect(gate.timedOut.withLock { $0 } == false)
    await renaming.value
    await coordinator.deleteAudio(meetingID: meetingID)
    let disk = try harness.store.load(id: meetingID)
    #expect(disk.title == nil)
    #expect(disk.state == .recording)
    #expect(disk.audioKept == false)
    #expect(coordinator.record(id: meetingID) == disk)
  }

  @Test("a newer write that fails keeps an earlier change still on its way")
  func failedNewerWriteKeepsEarlierChange() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    let recorder = try #require(harness.recorders.first)
    let gate = harness.writeGate
    gate.failWrites(inState: .interrupted)
    gate.arm()
    // Write A (a rename) is held; quit releases it from inside, so A lands on disk but its
    // acknowledgement can only run after quit's write B (built on A) has failed.
    let renaming = Task { await coordinator.rename(meetingID: meetingID, title: "Before") }
    #expect(await Task.detached { Self.waitBlocking(gate.entered) }.value == .success)
    recorder.onStopForQuit = { gate.release.signal() }
    coordinator.prepareForTermination(deadline: .now() + 5)
    #expect(gate.timedOut.withLock { $0 } == false)
    #expect(coordinator.notice == .storageFailed)
    await renaming.value
    // The next change is built on A, not on the copy from before A.
    await coordinator.deleteAudio(meetingID: meetingID)
    let disk = try harness.store.load(id: meetingID)
    #expect(disk.title == "Before")
    #expect(disk.audioKept == false)
    #expect(disk.state == .recording)
    #expect(coordinator.record(id: meetingID) == disk)
  }

  @Test("a bounded write still running at its deadline reports once: a late success is shown and acted on")
  func lateBoundedSuccess() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    let gate = harness.writeGate
    // The mark itself is held past Delete All's second.
    gate.arm()
    let refused = Task.detached { () -> Bool in
      _ = Self.waitBlocking(gate.entered)
      return true
    }
    #expect(await coordinator.deleteForHistoryDeleteAll(meetingIDs: [meetingID]) == false)
    #expect(await refused.value)
    gate.release.signal()
    #expect(gate.timedOut.withLock { $0 } == false)
    // Marked after all: shown, then deleted like any marked meeting.
    await Self.eventually("deleted") { coordinator.record(id: meetingID) == nil }
    #expect(FileManager.default.fileExists(atPath: harness.store.folder(for: meetingID).path) == false)
  }

  /// #4075 S1: Delete All's late-success route reaches the same deletion authority, and that
  /// deletion now waits on History's queued row removal. While it waits the mark stays and
  /// the meeting is still listed; afterwards the row goes once and the folder after it.
  @Test("Delete All's late-marked meeting waits on History's row removal, then goes")
  func lateBoundedSuccessWaitsOnHistoryRemoval() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meeting = try onlyMeeting(harness)
    let meetingID = meeting.id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    let removal = Gate()
    harness.removeGate = removal
    defer { removal.open() }
    let gate = harness.writeGate
    gate.arm()
    defer { gate.release.signal() }
    // A blocking semaphore wait, so it runs detached, off the main actor the marking awaits on.
    let refused = Task.detached {
      Self.waitBlocking(gate.entered) == .success
    }
    #expect(await coordinator.deleteForHistoryDeleteAll(meetingIDs: [meetingID]) == false)
    try #require(await refused.value, "the bounded deletion mark never started")
    gate.release.signal()
    // The late success routes to `delete(meetingID:)`, which waits on the History removal.
    await Self.eventually("removal held") { removal.parked }
    #expect(gate.timedOut.withLock { $0 } == false)
    #expect(try harness.store.load(id: meetingID).deletionRequested, "the mark stays")
    #expect(coordinator.record(id: meetingID) != nil, "the meeting stays until its folder goes")
    removal.open()
    await Self.eventually("deleted") { coordinator.record(id: meetingID) == nil }
    #expect(harness.removedRows == [meeting.transcriptID], "the row was removed once")
    #expect(FileManager.default.fileExists(atPath: harness.store.folder(for: meetingID).path) == false)
  }

  @Test("a bounded write still running at its deadline that then fails rolls back to the disk")
  func lateBoundedFailure() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    let gate = harness.writeGate
    gate.arm()
    gate.failNext(1)
    // Quit's interrupted write starts, is held past its deadline, then fails.
    coordinator.prepareForTermination(deadline: .now() + .milliseconds(200))
    #expect(coordinator.record(id: meetingID)?.state == .recording)
    gate.release.signal()
    #expect(gate.timedOut.withLock { $0 } == false)
    await Self.eventually("failure reported") { coordinator.notice == .storageFailed }
    #expect(coordinator.record(id: meetingID)?.state == .recording)
    #expect(try harness.store.load(id: meetingID).state == .recording)
  }

  /// Two finished meetings, in creation order.
  private func twoReadyMeetings(_ harness: Harness) async throws -> (UUID, UUID) {
    let coordinator = harness.coordinator
    var ids: [UUID] = []
    for _ in 0..<2 {
      await coordinator.start(from: .history)
      let id = try #require(coordinator.meetings.first { !ids.contains($0.id) }?.id)
      ids.append(id)
      await coordinator.stop(reason: .user)
      await Self.eventually("ready") {
        coordinator.record(id: id)?.state == .ready && coordinator.processing == nil
      }
    }
    return (ids[0], ids[1])
  }

  #if DEBUG
  /// #4102: one second for the whole Delete All. A deadline taken per meeting would give each
  /// later meeting a fresh second, so History could hold its queue for a second per meeting.
  @Test("Delete All gives every meeting's mark the same deadline")
  func deleteAllSharesOneDeadline() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    let (first, second) = try await twoReadyMeetings(harness)
    #expect(await coordinator.deleteForHistoryDeleteAll(meetingIDs: [first, second]))
    let deadlines = coordinator.deleteAllMarkDeadlinesForTesting
    #expect(deadlines.count == 2)
    #expect(Set(deadlines.map(\.uptimeNanoseconds)).count == 1, "one deadline for both marks")
    await Self.eventually("both deleted") { coordinator.meetings.isEmpty }
  }
  #endif

  /// #4102 §2.1: one mark that fails refuses History's bulk removal, but a meeting already
  /// marked still goes on its own, so its audio is never left without a row.
  @Test("one failed mark refuses Delete All, and the meeting marked before it is still deleted")
  func deleteAllMixedMarks() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    let (first, second) = try await twoReadyMeetings(harness)
    harness.writeGate.failWrites { $0.id == second && $0.deletionRequested }
    #expect(await coordinator.deleteForHistoryDeleteAll(meetingIDs: [first, second]) == false)
    #expect(coordinator.notice == .storageFailed)
    await Self.eventually("the marked one deleted") { coordinator.record(id: first) == nil }
    #expect(FileManager.default.fileExists(atPath: harness.store.folder(for: first).path) == false)
    #expect(try harness.store.load(id: second).deletionRequested == false)
    #expect(coordinator.record(id: second)?.deletionRequested == false)
  }

  /// #4102: the suspending path's late failure (lateBoundedFailure covers quit's blocking one).
  /// When this is wrong, a mark that never landed starts a deletion, or the shown meeting keeps
  /// a mark the disk does not have. About one second: the mark must still be running at the
  /// real one-second Delete All deadline, which has no test seam on purpose (like the other
  /// held-mark tests here).
  @Test("Delete All's mark still running at its deadline that then fails rolls back and deletes nothing")
  func deleteAllLateFailure() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    let gate = harness.writeGate
    gate.arm()
    gate.failNext(1)
    defer { gate.release.signal() }
    let entered = Task.detached { Self.waitBlocking(gate.entered) == .success }
    #expect(await coordinator.deleteForHistoryDeleteAll(meetingIDs: [meetingID]) == false)
    try #require(await entered.value, "the mark never started")
    gate.release.signal()
    await Self.eventually("failure reported") { coordinator.notice == .storageFailed }
    await Self.drainMeetingFiles()
    #expect(gate.timedOut.withLock { $0 } == false)
    #expect(coordinator.record(id: meetingID)?.deletionRequested == false)
    #expect(try harness.store.load(id: meetingID).deletionRequested == false)
    #expect(harness.removedRows.isEmpty, "nothing was deleted")
  }

  /// #4102 §5: a second Delete All can arrive while the first one's meetings are still being
  /// deleted; marking an already marked meeting again is allowed and removes nothing twice.
  @Test("a second Delete All while the first one's meeting is still deleting is accepted")
  func deleteAllTwice() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meeting = try onlyMeeting(harness)
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meeting.id)?.state == .ready && coordinator.processing == nil
    }
    let removal = Gate()
    harness.removeGate = removal
    defer { removal.open() }
    #expect(await coordinator.deleteForHistoryDeleteAll(meetingIDs: [meeting.id]))
    await Self.eventually("first deletion waiting on its row") { removal.parked }
    #expect(await coordinator.deleteForHistoryDeleteAll(meetingIDs: [meeting.id]))
    removal.open()
    await Self.eventually("deleted") { coordinator.record(id: meeting.id) == nil }
    await Self.drainMeetingFiles()
    #expect(coordinator.record(id: meeting.id) == nil, "not brought back")
    #expect(harness.removedRows == [meeting.transcriptID], "the row was removed once")
    #expect(FileManager.default.fileExists(atPath: harness.store.folder(for: meeting.id).path) == false)
  }

  #if DEBUG
  /// #4102 §5: while a mark is held, an edit of that meeting is built on the marked copy, and a
  /// meeting started meanwhile is not one of Delete All's targets.
  @Test("during a held Delete All mark, an edit keeps the mark and a new meeting is left alone")
  func editAndNewMeetingDuringMark() async throws {
    let harness = try Harness()
    // The deletion that follows the mark stops at its row, so the marked meeting stays to read.
    harness.removeError = CocoaError(.fileWriteNoPermission)
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    let gate = harness.writeGate
    gate.arm()
    defer { gate.release.signal() }
    let deleting = Task { await coordinator.deleteForHistoryDeleteAll(meetingIDs: [meetingID]) }
    try #require(
      await Task.detached { Self.waitBlocking(gate.entered) }.value == .success,
      "the mark never started")
    let renaming = Task { await coordinator.rename(meetingID: meetingID, title: "During") }
    let starting = Task { await coordinator.start(from: .history) }
    await Self.eventually("edit and Start entered while marking", drainFiles: false) {
      coordinator.liveRecordForTesting(meetingID)?.title == "During"
        && coordinator.phase == .starting
    }
    gate.release.signal()
    #expect(await deleting.value)
    await renaming.value
    await starting.value
    await Self.drainMeetingFiles()
    let disk = try harness.store.load(id: meetingID)
    #expect(disk.title == "During")
    #expect(disk.deletionRequested, "the edit kept the mark")
    let newer = try #require(coordinator.meetings.first { $0.id != meetingID })
    #expect(newer.deletionRequested == false)
    #expect(try harness.store.load(id: newer.id).deletionRequested == false)
  }
  #endif

  #if DEBUG
  /// #4102 §5: a meeting the user deletes on its own while Delete All's mark is held goes once
  /// and is never brought back by the mark's answer or Delete All's own deletion.
  @Test("a meeting deleted on its own during a held Delete All mark goes once and stays gone")
  func individualDeleteDuringMark() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meeting = try onlyMeeting(harness)
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meeting.id)?.state == .ready && coordinator.processing == nil
    }
    let gate = harness.writeGate
    gate.arm()
    defer { gate.release.signal() }
    let deletingAll = Task { await coordinator.deleteForHistoryDeleteAll(meetingIDs: [meeting.id]) }
    try #require(
      await Task.detached { Self.waitBlocking(gate.entered) }.value == .success,
      "the mark never started")
    let deletingOne = Task { await coordinator.delete(meetingID: meeting.id) }
    await Self.eventually("individual deletion entered while marking", drainFiles: false) {
      coordinator.isDeletingForTesting(meeting.id)
    }
    gate.release.signal()
    #expect(await deletingAll.value)
    _ = await deletingOne.value
    await Self.eventually("deleted") { coordinator.record(id: meeting.id) == nil }
    await Self.drainMeetingFiles()
    #expect(coordinator.record(id: meeting.id) == nil, "not brought back")
    #expect(coordinator.meetings.isEmpty)
    #expect(harness.removedRows == [meeting.transcriptID], "the row was removed once")
    #expect(FileManager.default.fileExists(atPath: harness.store.folder(for: meeting.id).path) == false)
  }
  #endif

  #if DEBUG
  /// #4102 second pass: Delete All's mark is in the live copy while it waits, so a segment save
  /// can copy it and land after the mark itself was withdrawn. That durable mark must still
  /// delete the meeting; otherwise History hides a meeting that keeps recording until relaunch.
  /// About one second: the mark must be withdrawn at the real Delete All deadline.
  @Test("a segment save that lands Delete All's withdrawn mark still deletes the recording meeting")
  func inheritedMarkStillDeletes() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    let recorder = try #require(harness.recorders.first)
    let gate = harness.writeGate
    gate.arm()
    defer { gate.release.signal() }
    // An earlier segment save holds the queue past Delete All's second.
    recorder.onSegment(
      .microphone,
      MeetingSegmentInfo(index: 1, fileName: "mic-00001-s000000000.caf", startMs: 0, frameCount: 16_000))
    try #require(
      await Task.detached { Self.waitBlocking(gate.entered) }.value == .success,
      "the first segment save never started")
    let deletingAll = Task { await coordinator.deleteForHistoryDeleteAll(meetingIDs: [meetingID]) }
    await Self.eventually("mark waiting", drainFiles: false) {
      coordinator.liveRecordForTesting(meetingID)?.deletionRequested == true
    }
    // The next segment save copies the marked live record and queues behind the mark. It ends
    // 30 s of recorded audio after the first, so it saves (#4118 spacing); the saved record
    // carries only the newest segment while recording.
    recorder.onSegment(
      .microphone,
      MeetingSegmentInfo(
        index: 2, fileName: "mic-00002-s000031000.caf", startMs: 31_000, frameCount: 16_000))
    await Self.eventually("second segment queued with the mark", drainFiles: false) {
      coordinator.liveRecordForTesting(meetingID)?.segments[.microphone]?.last?.index == 2
    }
    #expect(await deletingAll.value == false, "the mark was withdrawn at its deadline")
    gate.release.signal()
    await Self.eventually("deleted") { coordinator.record(id: meetingID) == nil }
    #expect(coordinator.isRecording == false)
    #expect(gate.timedOut.withLock { $0 } == false)
    #expect(FileManager.default.fileExists(atPath: harness.store.folder(for: meetingID).path) == false)
  }
  #endif

  /// #4102 cloud review: a pass that finishes while Delete All's mark is still unconfirmed must
  /// not throw its result away on that provisional mark. When this is wrong and the mark then
  /// fails, the meeting is left unmarked in `.processing` with no pass to finish it until a
  /// manual retry or relaunch. Here the pass's commit waits behind the mark on the file queue,
  /// so it commits the meeting as ready once the mark has failed (#3973 C2). About one second:
  /// the mark must still be running at the real Delete All deadline.
  @Test("a pass that finishes during an unconfirmed Delete All mark is not stranded when the mark fails")
  func passDuringFailedMarkNotStranded() async throws {
    let harness = try Harness()
    let job = Gate()
    defer { job.open() }
    harness.jobBehavior = { _ in
      await job.wait()
      return Self.result()
    }
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("pass running") { job.parked }
    await Self.drainMeetingFiles()
    let gate = harness.writeGate
    gate.arm()
    gate.failNext(1)
    defer { gate.release.signal() }
    let deletingAll = Task { await coordinator.deleteForHistoryDeleteAll(meetingIDs: [meetingID]) }
    try #require(
      await Task.detached { Self.waitBlocking(gate.entered) }.value == .success,
      "the mark never started")
    // The pass finishes while the mark is held: its result is built on the marked live copy.
    job.open()
    #expect(await deletingAll.value == false, "the mark was still running at its deadline")
    gate.release.signal()
    // #3973 C2: the commit's receipt write queues behind the held mark, so the ready record is
    // built after the mark failed and was rolled back: the meeting ends ready (Delete All already
    // reported it refused), never left processing.
    await Self.eventually("not left processing") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    #expect(gate.timedOut.withLock { $0 } == false)
    #expect(coordinator.record(id: meetingID)?.deletionRequested == false)
  }

  // MARK: - Work facts

  @Test("model work and in-flight work follow the pass, and each change is announced")
  func workFacts() async throws {
    let harness = try Harness()
    let gate = Gate()
    var job: FakeJob?
    harness.jobBehavior = { _ in
      job = harness.jobs.last
      job?.isEngineResident = true
      job?.isUnitInFlight = true
      await gate.wait()
      job?.isEngineResident = false
      job?.isUnitInFlight = false
      return Self.result()
    }
    let coordinator = harness.coordinator
    #expect(coordinator.isWorkInFlight == false)
    await coordinator.start(from: .history)
    #expect(coordinator.isCapturing)
    #expect(coordinator.isWorkInFlight)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("unit running") { gate.parked }
    #expect(coordinator.isMeetingModelWorkActive)
    #expect(coordinator.isWorkInFlight)
    let changesBefore = harness.workChanges
    gate.open()
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    #expect(coordinator.isMeetingModelWorkActive == false)
    #expect(coordinator.isWorkInFlight == false)
    #expect(harness.workChanges > changesBefore)
  }

  @Test("a queued meeting alone does not block a relaunch")
  func queuedDoesNotBlockRelaunch() async throws {
    let harness = try Harness()
    harness.freeBytes = 50_000_000_000
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try harness.store.create(record)
    record.state = .queued
    try harness.store.save(record)
    // Low disk keeps it queued.
    harness.freeBytes = 10
    let coordinator = harness.coordinator
    coordinator.launch()
    // #3973 C2: launch settles commit receipts before the queue starts, so wait for the queue.
    await Self.eventually("queue waited for space") { coordinator.notice == .lowDisk }
    #expect(coordinator.record(id: record.id)?.state == .queued)
    #expect(coordinator.isWorkInFlight == false)
  }

  @Test("a queue stopped by a full disk resumes from Transcribe again once space is free")
  func lowDiskResume() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    // The disk fills during the recording: after Stop the meeting is queued and waits.
    harness.freeBytes = 10
    await coordinator.stop(reason: .user)
    await Self.eventually("waits for space") { coordinator.queueWaitsForSpace }
    let queued = try #require(coordinator.record(id: meetingID))
    #expect(queued.state == .queued)
    #expect(coordinator.canTranscribeAgain(meetingID), "the detail offers Transcribe again")

    // Still full: Transcribe again checks the disk again and keeps waiting, writing nothing.
    let writesBefore = harness.writeGate.written.withLock { $0.count }
    #expect(await coordinator.transcribeAgain(meetingID: meetingID, engine: .parakeet))
    #expect(harness.writeGate.written.withLock { $0.count } == writesBefore, "no record write")
    await Self.eventually("checked again") { coordinator.queueWaitsForSpace }
    #expect(coordinator.record(id: meetingID)?.state == .queued)

    harness.freeBytes = 50_000_000_000
    await coordinator.transcribeAgain(meetingID: meetingID, engine: .parakeet)
    await Self.eventually("ready") { coordinator.record(id: meetingID)?.state == .ready }
    #expect(coordinator.queueWaitsForSpace == false)
  }

  @Test("a History row whose meeting is gone is deleted alone; a folder still on disk is kept")
  func orphanRowDeletion() async throws {
    let harness = try Harness()
    let coordinator = harness.coordinator
    var other = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try harness.store.create(other)
    other.state = .ready
    try harness.store.save(other)
    coordinator.launch()
    await Self.eventually("listed") { coordinator.record(id: other.id) != nil }

    let orphan = UUID()
    let orphanRow = UUID()
    harness.meetingRows[orphan] = [orphanRow]
    harness.meetingRows[other.id] = [other.transcriptID]
    await coordinator.delete(meetingID: orphan)
    #expect(harness.removedRows == [orphanRow], "only the orphan's own row")
    #expect(coordinator.record(id: other.id) != nil, "the other meeting is untouched")

    // A folder that is still there (unreadable, no record) is never removed from History.
    let kept = UUID()
    harness.meetingRows[kept] = [UUID()]
    try FileManager.default.createDirectory(
      at: harness.store.folder(for: kept), withIntermediateDirectories: true)
    #expect(await coordinator.deleteOrphan(meetingID: kept) == false)
    #expect(harness.removedRows == [orphanRow])
    #expect(FileManager.default.fileExists(atPath: harness.store.folder(for: kept).path))

    // A folder whose parent cannot be read is not "absent": refused, the row stays.
    let hidden = UUID()
    harness.meetingRows[hidden] = [UUID()]
    let locked = harness.root.appendingPathComponent("locked", isDirectory: true)
    try FileManager.default.createDirectory(
      at: locked.appendingPathComponent(hidden.uuidString), withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
    }
    #expect(
      MeetingCoordinator.confirmedAbsent(locked.appendingPathComponent(hidden.uuidString)) == false,
      "an unreadable path is never confirmed absent")
    #expect(
      MeetingCoordinator.confirmedAbsent(harness.root.appendingPathComponent("nothing-here")))
    #expect(harness.removedRows == [orphanRow])
  }

  @Test("concurrent meeting delete shares bounded silence failure and post-silence outcome (#4891)")
  func concurrentDeleteSharesSilenceTimeoutAndPreservesMeeting() async throws {
    @MainActor
    final class WedgedOutput: MeetingPlaybackOutput {
      private(set) var stops = 0
      var pendingSilenced: (@MainActor () -> Void)?
      func start(_ ready: @escaping @MainActor (Bool) -> Void) { ready(true) }
      func activate(_ ready: @escaping @MainActor (Bool) -> Void) { ready(true) }
      func flush(_ resumed: @escaping @MainActor (Bool) -> Void) { resumed(true) }
      func suspend() {}
      func enqueue(_ samples: [Float], played: @escaping @MainActor () -> Void) {}
      func stop(_ silenced: @escaping @MainActor () -> Void) {
        stops += 1
        pendingSilenced = silenced
      }
      func setRate(_ rate: Float) {}
    }

    final class SleepGate: @unchecked Sendable {
      private let lock = NSLock()
      private var enteredWaiter = MeetingPlaybackControllerTests.SignalLatch()
      private var continuations: [CheckedContinuation<Void, Never>] = []
      private var isOpen = false
      private var totalSleeps = 0

      var sleepCount: Int { lock.withLock { totalSleeps } }

      func sleep() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
          let (resumeImmediately, latch) = lock.withLock {
            () -> (Bool, MeetingPlaybackControllerTests.SignalLatch) in
            totalSleeps += 1
            let currentLatch = enteredWaiter
            if isOpen { return (true, currentLatch) }
            continuations.append(cont)
            return (false, currentLatch)
          }
          latch.fire()
          if resumeImmediately { cont.resume() }
        }
      }

      func waitUntilEntered(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let latch = lock.withLock { enteredWaiter }
        try await latch.wait("silence timeout sleep entered", sourceLocation: sourceLocation)
      }

      func triggerTimeout() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
          isOpen = true
          enteredWaiter = MeetingPlaybackControllerTests.SignalLatch()
          defer { continuations.removeAll() }
          return continuations
        }
        for cont in pending { cont.resume() }
      }

      func resetAndDrain() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
          isOpen = false
          enteredWaiter = MeetingPlaybackControllerTests.SignalLatch()
          defer { continuations.removeAll() }
          return continuations
        }
        for cont in pending { cont.resume() }
      }

      func drainAll() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
          isOpen = true
          enteredWaiter = MeetingPlaybackControllerTests.SignalLatch()
          defer { continuations.removeAll() }
          return continuations
        }
        for cont in pending { cont.resume() }
      }
    }

    func boundedResult(
      _ task: Task<Bool, Never>,
      label: String,
      sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> Bool {
      let latch = MeetingPlaybackControllerTests.SignalLatch()
      let resultBox = OSAllocatedUnfairLock<Bool?>(initialState: nil)
      let driver = Task {
        let value = await task.value
        resultBox.withLock { $0 = value }
        latch.fire()
      }
      defer { driver.cancel() }
      try await latch.wait(label, sourceLocation: sourceLocation)
      return try #require(resultBox.withLock { $0 }, sourceLocation: sourceLocation)
    }

    let sleepGate = SleepGate()
    defer { sleepGate.drainAll() }
    let arbiter = PlaybackArbiter(silenceTimeout: .seconds(5)) { _ in
      await sleepGate.sleep()
    }
    let harness = try Harness()
    let coordinator = harness.coordinator
    coordinator.playbackArbiter = arbiter
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }

    let source = try #require(coordinator.playbackSource(meetingID: meetingID))
    let wedgedOutput = WedgedOutput()
    defer { wedgedOutput.pendingSilenced?() }
    let player = MeetingPlaybackController(
      source: source, output: wedgedOutput, meetingID: meetingID, arbiter: arbiter)
    player.play()
    #expect(player.state == .playing)

    let first = Task { await coordinator.delete(meetingID: meetingID) }
    try await sleepGate.waitUntilEntered()
    let secondJoined = MeetingPlaybackControllerTests.SignalLatch()
    let second = Task { @MainActor in
      secondJoined.fire()
      return await coordinator.delete(meetingID: meetingID)
    }
    try await secondJoined.wait("second concurrent delete joined")
    await Task.yield()

    sleepGate.triggerTimeout()
    #expect(try await boundedResult(first, label: "first concurrent delete") == false)
    #expect(try await boundedResult(second, label: "second concurrent delete") == false)
    #expect(sleepGate.sleepCount == 1, "concurrent delete callers must share one preflight timer")
    #expect(wedgedOutput.stops == 1)
    #expect(coordinator.record(id: meetingID)?.deletionRequested == false)
    #expect(try !harness.store.segmentFiles(meeting: meetingID).isEmpty)

    // When a second caller joins during silence or mark persistence and the mark write fails,
    // both callers receive false instead of the second returning true prematurely.
    sleepGate.resetAndDrain()
    let gate = harness.writeGate
    gate.arm()
    gate.failNext(1)
    defer { gate.release.signal() }

    let failingFirst = Task { await coordinator.delete(meetingID: meetingID) }
    try await sleepGate.waitUntilEntered()
    wedgedOutput.pendingSilenced?()
    wedgedOutput.pendingSilenced = nil
    sleepGate.drainAll()
    try #require(
      await Task.detached { Self.waitBlocking(gate.entered) }.value == .success,
      "the mark never started")
    let failingSecondJoined = MeetingPlaybackControllerTests.SignalLatch()
    let failingSecond = Task { @MainActor in
      failingSecondJoined.fire()
      return await coordinator.delete(meetingID: meetingID)
    }
    try await failingSecondJoined.wait("second mark-write caller joined")
    await Task.yield()

    gate.release.signal()
    #expect(try await boundedResult(failingFirst, label: "first mark-write delete") == false)
    #expect(try await boundedResult(failingSecond, label: "second mark-write delete") == false)
    #expect(coordinator.record(id: meetingID)?.deletionRequested == false)
  }

  @Test("Delete All holds meeting playback across late mark and releases when it fails (#4891)")
  func deleteForHistoryDeleteAllHoldsPlaybackAcrossLateFailure() async throws {
    let arbiter = PlaybackArbiter()
    let harness = try Harness()
    let coordinator = harness.coordinator
    coordinator.playbackArbiter = arbiter
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }
    await Self.drainMeetingFiles()

    let gate = harness.writeGate
    gate.arm()
    gate.failNext(1)
    defer { gate.release.signal() }

    let deletingAll = Task { await coordinator.deleteForHistoryDeleteAll(meetingIDs: [meetingID]) }
    try #require(
      await Task.detached { Self.waitBlocking(gate.entered) }.value == .success,
      "the mark never started")
    #expect(await deletingAll.value == false)
    // Playback remains blocked while the bounded write is still in flight.
    #expect(arbiter.mayStart(.meeting(meetingID)) == false)

    gate.release.signal()
    await Self.eventually("failed late mark rolls back and releases deletion hold") {
      coordinator.notice == .storageFailed
    }
    #expect(arbiter.mayStart(.meeting(meetingID)))
    #expect(coordinator.record(id: meetingID)?.deletionRequested == false)
  }

  @Test("retention skips playing meetings without stopping them and removes paused ones (#4891)")
  func removeAudioForRetentionSkipsPlayingAndRemovesPaused() async throws {
    let arbiter = PlaybackArbiter()
    let harness = try Harness()
    let coordinator = harness.coordinator
    coordinator.playbackArbiter = arbiter
    await coordinator.start(from: .history)
    let meetingID = try onlyMeeting(harness).id
    await coordinator.stop(reason: .user)
    await Self.eventually("ready") {
      coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
    }

    let source = try #require(coordinator.playbackSource(meetingID: meetingID))
    let output = MeetingPlaybackControllerTests.FakeOutput()
    let player = MeetingPlaybackController(
      source: source, output: output, meetingID: meetingID, arbiter: arbiter)
    player.play()
    #expect(player.state == .playing)

    #expect(await coordinator.removeAudioForRetention(meetingID: meetingID, stillEligible: { _ in true }) == .skipped)
    #expect(output.stops == 0, "playing meeting must not be stopped by retention")
    #expect(player.state == .playing)

    player.pause()
    #expect(player.state == .paused)
    #expect(await coordinator.removeAudioForRetention(meetingID: meetingID, stillEligible: { _ in true }) == .removed)
    #expect(output.stops >= 1)
    #expect(player.state == .unavailable)
    #expect(try harness.store.segmentFiles(meeting: meetingID).isEmpty)
  }

  @Test("off-main mic check reserves .starting, cleans up on deny/unavailable/setupReset/stop, and honors supplied outcome")
  func offMainMicCheckAndPhaseCleanup() async throws {
    // 1. Held check reserves .starting, rejects concurrent start as .notIdle, and .unavailable recovers to .idle.
    let unavailableHarness = try Harness()
    let entered = Gate()
    let release = Gate()
    var outcomeToReturn: PermissionQueryOutcome<AVAuthorizationStatus> = .unavailable
    unavailableHarness.checkMicrophone = {
      entered.open()
      await release.wait()
      return outcomeToReturn
    }
    let pending = Task { await unavailableHarness.coordinator.start(from: .menu) }
    await entered.wait()
    #expect(unavailableHarness.coordinator.phase == .starting)
    #expect(await unavailableHarness.coordinator.start(from: .menu) == .notIdle)
    #expect(unavailableHarness.micChecks == 1)

    release.open()
    let unavailableOutcome = await pending.value
    #expect(unavailableOutcome == .refused(.microphoneUnavailable))
    #expect(unavailableHarness.coordinator.phase == .idle)
    #expect(unavailableHarness.coordinator.notice == .microphoneUnavailable)
    #expect(
      unavailableHarness.ended == [
        .startFailed(entryPoint: .menu, microphone: .failed, callSound: .off)
      ])
    #expect(unavailableHarness.recorders.isEmpty)

    outcomeToReturn = .value(.authorized)
    if case .recording = await unavailableHarness.coordinator.start(from: .menu) {
      await unavailableHarness.coordinator.stop(reason: .user)
    } else {
      Issue.record("expected start after .unavailable recovery to begin recording")
    }

    // 2. Denied off-main check emits startFailed and cleans up .starting -> .idle.
    let deniedHarness = try Harness()
    deniedHarness.checkMicrophone = { .value(.denied) }
    #expect(await deniedHarness.coordinator.start(from: .menu) == .refused(.microphoneDenied))
    #expect(deniedHarness.coordinator.phase == .idle)
    #expect(deniedHarness.coordinator.notice == .microphoneDenied)
    #expect(
      deniedHarness.ended == [
        .startFailed(entryPoint: .menu, microphone: .denied, callSound: .off)
      ])

    // 3. Setup reset during the await releases .starting -> .idle as .superseded.
    let resetHarness = try Harness()
    resetHarness.checkMicrophone = {
      resetHarness.isSetUp = false
      return .value(.authorized)
    }
    #expect(await resetHarness.coordinator.start(from: .menu) == .superseded(meetingID: nil))
    #expect(resetHarness.coordinator.phase == .idle)
    #expect(resetHarness.coordinator.notice == nil)
    #expect(resetHarness.ended.isEmpty)
    #expect(resetHarness.recorders.isEmpty)

    // 4. Stop during .starting supersedes the in-flight mic check via startGeneration ownership.
    let stopHarness = try Harness()
    let stopEntered = Gate()
    let stopRelease = Gate()
    stopHarness.checkMicrophone = {
      stopEntered.open()
      await stopRelease.wait()
      return .value(.authorized)
    }
    let stoppedStart = Task { await stopHarness.coordinator.start(from: .menu) }
    await stopEntered.wait()
    #expect(stopHarness.coordinator.phase == .starting)
    await stopHarness.coordinator.stop(reason: .user)
    #expect(stopHarness.coordinator.phase == .idle)
    stopRelease.open()
    #expect(await stoppedStart.value == .superseded(meetingID: nil))
    #expect(stopHarness.coordinator.phase == .idle)
    #expect(stopHarness.coordinator.notice == nil)
    #expect(stopHarness.recorders.isEmpty)

    // 5. Supplied .authorized outcome skips checkMicrophone.
    let precheckedHarness = try Harness()
    precheckedHarness.checkMicrophone = { .value(.denied) }
    if case .recording = await precheckedHarness.coordinator.start(
      from: .menu, microphone: .value(.authorized))
    {
      #expect(precheckedHarness.micChecks == 0)
      await precheckedHarness.coordinator.stop(reason: .user)
    } else {
      Issue.record("expected supplied .authorized outcome to bypass checkMicrophone")
    }

    // 6. startWouldBeRefused(includingMicrophone: false) ignores mic refusal.
    let refuseHarness = try Harness()
    var deniedDeps = refuseHarness.dependencies()
    deniedDeps.microphoneAuthorized = { false }
    let refuseCoordinator = MeetingCoordinator(dependencies: deniedDeps)
    #expect(refuseCoordinator.startWouldBeRefused() == true)
    #expect(refuseCoordinator.startWouldBeRefused(includingMicrophone: false) == false)
  }
}
