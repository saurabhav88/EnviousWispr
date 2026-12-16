import CoreAudio
import EnviousWisprAppKitTestSupport
import Foundation
import Testing
import os

@testable import EnviousWisprAppKit
@testable import EnviousWisprAudio
@testable import EnviousWisprCore
@testable import EnviousWisprStorage

/// #4934: verifies process-wide quit ordering (dictation stop -> meeting closes & durable saves
/// -> single shared lane barrier even with no active meeting) and meeting restart routing.
@MainActor
@Suite("TerminationAudioOrder (#4934)", .tags(.productOutcome))
struct TerminationAudioOrderTests {

  @MainActor
  private final class LaneMic: MeetingMicrophoneSource {
    var onSamples: (@Sendable ([Float], Float) -> Void)?
    var onInterrupted: ((EngineInterruptionCause) -> Void)?
    var onStalled: (() -> Void)?
    private let lane: AudioUnitLane
    private(set) var stopCount = 0
    init(lane: AudioUnitLane) { self.lane = lane }
    func open(targetUID: String?, inputChannelByDeviceUID: [String: Int], startDeadline: ContinuousClock.Instant) async throws -> String? {
      "BuiltInMicrophoneDevice"
    }
    func beginDelivery() async throws {}
    func stopNow() {
      stopCount += 1
      lane.retire("microphone_release") {}
    }
  }

  private final class ImmediateCallSound: MeetingCallSoundSource, @unchecked Sendable {
    let handler: CallSoundPipeline.SampleHandler
    var stopCount = 0
    var summary = CallSoundSummary()
    var currentLevel: Float { 0 }
    init(handler: @escaping CallSoundPipeline.SampleHandler) { self.handler = handler }
    func start() throws {}
    func stop() { stopCount += 1 }
  }

  private final class EventLog: Sendable {
    private let entries = OSAllocatedUnfairLock<[String]>(initialState: [])
    func record(_ event: String) { entries.withLock { $0.append(event) } }
    var snapshot: [String] { entries.withLock { $0 } }
  }

  @MainActor
  private final class Rig {
    let store: MeetingStore
    let coordinator: MeetingCoordinator
    let clock = OSAllocatedUnfairLock<UInt64>(initialState: 1_000_000_000)
    var mic: LaneMic?
    var call: ImmediateCallSound?

    init(lane: AudioUnitLane, folder: URL) {
      let store = MeetingStore(root: folder)
      self.store = store
      let clock = self.clock
      var createdMic: ((LaneMic) -> Void)?
      var createdCall: ((ImmediateCallSound) -> Void)?
      let deps = MeetingCoordinator.Dependencies(
        store: store,
        makeRecorder: { cfg, onSeg, onFail in
          MeetingRecorder(
            configuration: cfg,
            sources: .init(
              makeMicrophone: {
                let m = LaneMic(lane: lane)
                createdMic?(m)
                return m
              },
              makeCallSound: { handler, _, _ in
                let c = ImmediateCallSound(handler: handler)
                createdCall?(c)
                return c
              },
              hostTime: { clock.withLock { $0 } }, reopenDelay: {}, echoPumpInterval: nil),
            onSegment: onSeg, onFailure: onFail)
        },
        makeJob: { _ in MeetingCoordinatorTests.FakeJob { _ in MeetingCoordinatorTests.result() } },
        microphoneSelection: { (nil, [:]) }, captureCallSound: { true },
        microphoneAuthorized: { true }, settleDictationHold: { true },
        freeDiskBytes: { 10_000_000_000 }, cachedFreeDiskBytes: { 10_000_000_000 }, saveTranscript: { t, _ in (t, nil) },
        durableHistoryRow: { _ in nil }, removeTranscriptRow: { _ in },
        meetingRowIDs: { _ in [] }, emitEnded: { _ in }, log: { _ in }, workChanged: {},
        beginActivity: { NSObject() }, endActivity: { _ in },
        recoverFolder: { MeetingTrackRecovery.recover(folder: $0, inventory: $1, identity: MeetingStore.audioFileIdentity(at:)) },
        saveCheckpoint: { try $0.save($1) }, writeCommitReceipt: { try $0.saveTranscriptReplacement($1) },
        writeRecord: { try $0.save($1) })
      self.coordinator = MeetingCoordinator(dependencies: deps)
      createdMic = { [weak self] in self?.mic = $0 }
      createdCall = { [weak self] in self?.call = $0 }
    }
  }

  /// #5424: the quit deadline for tests that need every save to finish. Real file work runs
  /// against it, so it only stops a hang; it is not a speed limit and is not the app's 1 s.
  private static let hangGuard: DispatchTimeInterval = .seconds(10)

  private static func makeTempDir(_ name: String) throws -> URL {
    let dir = TestTemporaryDirectory.url.appendingPathComponent("\(name)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  @Test("unrelated stuck retire never delays meeting echo/file closes or durable saves before shared barrier")
  func stuckUnrelatedRetireDoesNotDelayMeetingCloseAndSaves() async throws {
    let dir = try Self.makeTempDir("ew-4934-quit-order")
    defer { try? FileManager.default.removeItem(at: dir) }
    let lane = AudioUnitLane(label: "test.termination.stuck-retire")
    let stuckEntered = BoundedTestSignal()
    let releaseStuck = DispatchSemaphore(value: 0)
    defer { releaseStuck.signal() }
    lane.retire("microphone_release") {
      stuckEntered.fire()
      // deadline-fallback: released in defer; outlasts `hangGuard`, so it stays stuck throughout
      _ = releaseStuck.wait(timeout: .now() + 60)
    }
    #expect(await stuckEntered.wait())

    let rig = Rig(lane: lane, folder: dir)
    guard case .recording(let meetingID) = await rig.coordinator.start(from: .history) else {
      Issue.record("expected meeting to start recording")
      return
    }
    let mic = try #require(rig.mic)
    let call = try #require(rig.call)
    rig.clock.withLock { $0 += AudioConvertNanosToHostTime(500_000_000) }
    mic.onSamples?([Float](repeating: 0.15, count: 8_000), 0.2)
    [Float](repeating: 0.2, count: 8_000).withUnsafeBufferPointer {
      call.handler($0, rig.clock.withLock { $0 }, false)
    }
    rig.coordinator.documents.setNotes(meetingID, "Durable quit notes")

    let events = EventLog()
    var barrierFinished = true
    TerminationAudioSequence.run(
      deadline: .now() + Self.hangGuard,
      stopDictation: { events.record("stop_dictation") },
      prepareMeeting: { deadline in
        rig.coordinator.prepareForTermination(deadline: deadline)
        if (try? rig.store.load(id: meetingID))?.state == .interrupted {
          events.record("meeting_saved_interrupted")
        }
        if (try? rig.store.loadDocuments(meeting: meetingID))?.notes.contains("Durable quit notes") == true {
          events.record("meeting_notes_saved")
        }
      },
      waitLane: { remaining in
        events.record("lane_barrier_start")
        // The release never ends here, so a short wait shows that the barrier gives up.
        // test-fixture-timer: the saves are already done, so a busy Mac cannot miss it.
        barrierFinished = lane.retireAndWait(deadline: min(remaining, .now + .milliseconds(20)))
        events.record("lane_barrier_end")
      })

    #expect(events.snapshot == [
      "stop_dictation", "meeting_saved_interrupted", "meeting_notes_saved",
      "lane_barrier_start", "lane_barrier_end",
    ])
    let saved = try rig.store.load(id: meetingID)
    #expect(mic.stopCount == 1 && call.stopCount == 1 && saved.state == .interrupted && saved.wasInterrupted == true)
    #expect(try rig.store.loadDocuments(meeting: meetingID).notes.contains("Durable quit notes") && !barrierFinished)
  }

  @Test("quit stops dictation and runs the shared retirement barrier even without an active meeting")
  func dictationStopAndBarrierRunWithoutActiveMeeting() async throws {
    let dir = try Self.makeTempDir("ew-4934-quit-no-meeting")
    defer { try? FileManager.default.removeItem(at: dir) }
    let lane = AudioUnitLane(label: "test.termination.no-meeting")
    let rig = Rig(lane: lane, folder: dir)
    let events = EventLog()
    let dictationRetired = OSAllocatedUnfairLock(initialState: false)
    var barrierFinished = false
    TerminationAudioSequence.run(
      deadline: .now() + Self.hangGuard,
      stopDictation: {
        events.record("stop_dictation")
        lane.retire("microphone_release") {
          dictationRetired.withLock { $0 = true }
          events.record("dictation_retired")
        }
      },
      prepareMeeting: {
        events.record("prepare_meeting_idle")
        rig.coordinator.prepareForTermination(deadline: $0)
      },
      waitLane: {
        events.record("lane_barrier_start")
        barrierFinished = lane.retireAndWait(deadline: $0)
        events.record("lane_barrier_end")
      })
    #expect(
      barrierFinished && dictationRetired.withLock { $0 }
        && events.snapshot.first == "stop_dictation"
        && events.snapshot.contains("prepare_meeting_idle")
        && events.snapshot.contains("lane_barrier_start")
        && events.snapshot.last == "lane_barrier_end")
  }

  @Test("MeetingCoordinator routes ServiceRestarted to its active recorder")
  func meetingCoordinatorRoutesServiceRestartedToActiveRecorder() async throws {
    let dir = try Self.makeTempDir("ew-4934-meeting-restart")
    defer { try? FileManager.default.removeItem(at: dir) }
    let lane = AudioUnitLane(label: "test.termination.meeting-restart")
    let rig = Rig(lane: lane, folder: dir)
    guard case .recording = await rig.coordinator.start(from: .history) else {
      Issue.record("expected meeting to start recording")
      return
    }
    let initialMic = try #require(rig.mic)
    #expect(initialMic.stopCount == 0)
    rig.coordinator.handleAudioServiceRestarted()
    #expect(initialMic.stopCount == 1)
    rig.coordinator.prepareForTermination(deadline: .now() + 1)
    _ = lane.retireAndWait(deadline: .now + .seconds(2))
  }

  @Test("remaining continuous deadline clamps expired deadlines and always invokes barrier")
  func remainingContinuousDeadlineClampsExpired() {
    let (dispatchNow, continuousNow) = (DispatchTime(uptimeNanoseconds: 10_000_000_000), ContinuousClock.now)
    #expect(
      TerminationAudioSequence.continuousDeadline(
        from: DispatchTime(uptimeNanoseconds: 9_000_000_000), continuousNow: continuousNow,
        dispatchNow: dispatchNow) == continuousNow
        && TerminationAudioSequence.continuousDeadline(
          from: DispatchTime(uptimeNanoseconds: 10_250_000_000), continuousNow: continuousNow,
          dispatchNow: dispatchNow) == continuousNow + .milliseconds(250))
    var expiredDeadline: ContinuousClock.Instant?
    var order: [String] = []
    func sampleExpiredDeadline() -> DispatchTime {
      order.append("sample_deadline")
      return DispatchTime(uptimeNanoseconds: 1)
    }
    TerminationAudioSequence.run(
      deadline: sampleExpiredDeadline(),
      stopDictation: { order.append("stop_dictation") },
      beforeDeadline: { order.append("before_deadline") },
      prepareMeeting: { _ in order.append("prepare_meeting") },
      waitLane: {
        expiredDeadline = $0
        order.append("wait_lane")
      })
    #expect(
      order == ["stop_dictation", "before_deadline", "sample_deadline", "prepare_meeting", "wait_lane"]
        && expiredDeadline != nil && (expiredDeadline ?? .now) <= ContinuousClock.now)
  }

  #if DEBUG
    @Test("production quit sequence preserves dictation unfed spool tail as .interrupted before meeting saves and barrier")
    func dictationStopPreservesUnfedSpoolTailAsInterrupted() async throws {
      let dir = try Self.makeTempDir("ew-4934-quit-spool")
      defer { try? FileManager.default.removeItem(at: dir) }
      let (spoolDir, meetingDir) = (dir.appendingPathComponent("spool"), dir.appendingPathComponent("meetings"))
      try FileManager.default.createDirectory(at: spoolDir, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: meetingDir, withIntermediateDirectories: true)
      let (key, sessionID) = (Data(repeating: 9, count: RecoveryConstants.aesKeyByteCount), "quit-tail-session")
      let directive = RecoverySpoolDirective(
        enabled: true, recoverySessionID: sessionID,
        spoolPath: spoolDir.appendingPathComponent("\(sessionID).\(RecoveryConstants.fileExtension)").path,
        keyData: key,
        settingsSnapshot: RecordingSettingsSnapshot(
          backendType: .parakeet, backendSupportsLanguageDetection: false, languageMode: .auto,
          wordCorrectionEnabled: false, fillerRemovalEnabled: false, emojiFormatterEnabled: false,
          spokenPunctuationEnabled: false, spokenPunctuationStartWords: nil,
          spokenPunctuationEnglishPeriodWord: nil, customWordsVersion: nil, llmProvider: "none",
          llmModel: "none", egOneSize: nil, polishPromptVersion: nil, s1Control: nil,
          englishSpelling: nil, casualModeEnabled: nil))
      let manager = AudioCaptureManager()
      manager.installDiskSpaceCheckForTesting { _ in true }
      manager.isCapturing = true
      manager.armRecoverySpoolingForTesting(payload: try JSONEncoder().encode(directive))
      let tailSamples = (0..<4_000).map { Float($0) / 4_000.0 }
      manager.ingestSamples(tailSamples, level: 0.2)
      let lane = AudioUnitLane(label: "test.termination.spool-barrier")
      let rig = Rig(lane: lane, folder: meetingDir)
      let events = EventLog()
      var (spoolFlushed, barrierFinished) = (false, false)
      TerminationAudioSequence.run(
        deadline: .now() + Self.hangGuard,
        stopDictation: {
          events.record("stop_dictation")
          manager.stopForTermination()
          lane.retire("microphone_release") {}
        },
        prepareMeeting: {
          events.record("prepare_meeting")
          rig.coordinator.prepareForTermination(deadline: $0)
        },
        drainDictationSpool: {
          events.record("drain_spool")
          spoolFlushed = manager.waitForTerminationSpoolFlush(deadline: $0)
        },
        waitLane: {
          events.record("lane_barrier")
          barrierFinished = lane.retireAndWait(deadline: $0)
        })
      let recovered = try RecoverySpoolStore(directory: spoolDir).recover(
        recoverySessionID: sessionID, cipher: RecoverySpoolCipher(mode: .aesGcm256, keyData: key))
      #expect(
        events.snapshot == ["stop_dictation", "prepare_meeting", "drain_spool", "lane_barrier"]
          && spoolFlushed && barrierFinished && recovered.terminationReason == .interrupted
          && recovered.samples.count == tailSamples.count && !manager.isCapturing
          && manager.capturedSamples.isEmpty)
    }
  #endif
}
