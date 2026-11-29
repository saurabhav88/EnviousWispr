@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import Testing
import os

@testable import EnviousWisprAudio
@testable import EnviousWisprCore

/// #3972 R2, R14, R18, R27: when these fail, a meeting records nothing, records after the user
/// pressed Stop, keeps a microphone open, mislabels why call sound is missing, loses a quit's
/// last minute, or places audio at the wrong time.
@Suite("MeetingRecorder", .tags(.productOutcome), .serialized)
@MainActor
struct MeetingRecorderTests {

  // MARK: - Fakes

  /// A one-shot pause a fake can park in; the test waits (bounded) until something is parked,
  /// then lets it go. `open()` also releases anything parked, for cleanup.
  @MainActor
  final class Gate {
    private var parked: CheckedContinuation<Void, Never>?
    private var entryWaiters: [CheckedContinuation<Bool, Never>] = []
    private var opened = false

    func pass() async {
      guard !opened else { return }
      await withCheckedContinuation { continuation in
        parked = continuation
        let waiters = entryWaiters
        entryWaiters.removeAll()
        waiters.forEach { $0.resume(returning: true) }
      }
    }

    /// True once something is parked; false if nothing parked within `timeout`.
    func waitUntilParked(timeout: Duration = .seconds(10)) async -> Bool {
      guard parked == nil else { return true }
      return await withCheckedContinuation { continuation in
        entryWaiters.append(continuation)
        Task { @MainActor in
          // deadline-fallback: a regression that never parks fails the test instead of hanging.
          try? await Task.sleep(for: timeout)
          self.expire()
        }
      }
    }

    private func expire() {
      let waiters = entryWaiters
      entryWaiters.removeAll()
      waiters.forEach { $0.resume(returning: false) }
    }

    func open() {
      opened = true
      parked?.resume()
      parked = nil
    }
  }

  @MainActor
  final class FakeMicrophone: MeetingMicrophoneSource {
    var onSamples: (@Sendable ([Float], Float) -> Void)?
    var onInterrupted: ((EngineInterruptionCause) -> Void)?
    var onStalled: (() -> Void)?
    var openTargets: [String?] = []
    var openGate: Gate?
    var beginGate: Gate?
    var openError: Error?
    var preRoll: [Float]?
    var stopCount = 0
    var boundUID = "BuiltInMicrophoneDevice"

    /// #4601: the microphone-start deadline each open received, in order.
    var openDeadlines: [ContinuousClock.Instant] = []

    func open(
      targetUID: String?, inputChannelByDeviceUID: [String: Int],
      startDeadline: ContinuousClock.Instant
    ) async throws -> String? {
      openTargets.append(targetUID)
      openDeadlines.append(startDeadline)
      if let openGate { await openGate.pass() }
      if let openError { throw openError }
      return boundUID
    }

    func beginDelivery() async throws {
      if let preRoll { onSamples?(preRoll, 0.1) }
      if let beginGate { await beginGate.pass() }
    }

    func stopNow() { stopCount += 1 }
  }

  final class FakeCallSound: MeetingCallSoundSource, @unchecked Sendable {
    var startError: Error?
    var stopCount = 0
    /// Whether `start` ran on the main thread (it must not: macOS's prompt blocks it).
    private(set) var startedOnMainThread: Bool?
    /// When set, `start` waits for it (the macOS prompt still open), at most 10 s.
    var startHold: DispatchSemaphore?
    let startEntered = DispatchSemaphore(value: 0)
    /// Audio the tap hands over as its start returns, and again inside `stop`.
    var emitOnStart: [Float] = []
    var emitOnStop: [Float] = []
    let handler: CallSoundPipeline.SampleHandler
    /// #4121: what the recorder gave the source for its change rows.
    let onReport: MeetingRecorder.CallSoundReportHandler
    /// #4121: what `summary` returns; a test may change it to prove the recorder froze it.
    var summary = CallSoundSummary()
    /// #4121: what `summary` becomes inside `stop`, so a test proves it is read after stopping.
    var summaryAfterStop: CallSoundSummary?
    init(
      handler: @escaping CallSoundPipeline.SampleHandler,
      onReport: @escaping MeetingRecorder.CallSoundReportHandler = { _ in }
    ) {
      self.handler = handler
      self.onReport = onReport
    }
    func start() throws {
      startedOnMainThread = Thread.isMainThread
      startEntered.signal()
      _ = startHold?.wait(timeout: .now() + 10)  // deadline-fallback: around the test's release
      if let startError { throw startError }
      emit(emitOnStart)
    }
    func stop() {
      stopCount += 1
      if let summaryAfterStop { summary = summaryAfterStop }
      emit(emitOnStop)
    }
    private func emit(_ samples: [Float]) {
      guard !samples.isEmpty else { return }
      samples.withUnsafeBufferPointer { handler($0, 1_000_000_000, false) }
    }
    var currentLevel: Float { 0 }
  }

  final class Clock: Sendable {
    let now = OSAllocatedUnfairLock<UInt64>(initialState: 1_000_000_000)
    func advance(seconds: Double) {
      now.withLock { $0 += AudioConvertNanosToHostTime(UInt64(seconds * 1_000_000_000)) }
    }
  }

  /// The microphone hold's scheduled releases (#4248), run only when a test fires them, against
  /// the rig's own clock.
  final class ReleaseTimer: Sendable {
    let pending = OSAllocatedUnfairLock<[(UInt64, @Sendable () -> Void)]>(initialState: [])
    var scheduler: MeetingTrackWriter.ReleaseScheduler {
      .manual { [self] due, run in pending.withLock { $0.append((due, run)) } }
    }
    /// Runs every release due by `now`.
    func fire(upTo now: UInt64) {
      let due = pending.withLock { list -> [@Sendable () -> Void] in
        let ready = list.filter { $0.0 <= now }.map(\.1)
        list.removeAll { $0.0 <= now }
        return ready
      }
      due.forEach { $0() }
    }
  }

  final class Segments: Sendable {
    let list = OSAllocatedUnfairLock<[(MeetingTrackKind, MeetingSegmentInfo)]>(initialState: [])
    func of(_ track: MeetingTrackKind) -> [MeetingSegmentInfo] {
      list.withLock { $0.filter { $0.0 == track }.map(\.1) }
    }
  }

  @MainActor
  final class Box<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
  }

  fileprivate struct Rig {
    let meetingID: UUID
    let recorder: MeetingRecorder
    let microphones: [FakeMicrophone]
    let callBox: Box<[FakeCallSound]>
    let clock: Clock
    let segments: Segments
    let failureBox: Box<[MeetingTrackKind]>
    /// Yields each failure the recorder reports, in order.
    let failureSignal: AsyncStream<MeetingTrackKind>
    let reopenGate: Gate
    let folder: URL
    let releases: ReleaseTimer

    @MainActor func calls() -> [FakeCallSound] { callBox.value }
    @MainActor func failures() -> [MeetingTrackKind] { failureBox.value }
  }

  fileprivate func rig(
    microphones count: Int = 1, callSound: Bool = true, callSupported: Bool = true,
    callStartError: Error? = nil, callStartHold: DispatchSemaphore? = nil,
    folder existing: URL? = nil,
    onCallSoundReport: @escaping MeetingRecorder.CallSoundReportHandler = { _ in }
  ) throws -> Rig {
    let folder = try existing ?? MeetingAudioFixture.folder("MeetingRecorderTests")
    let microphones = (0..<count).map { _ in FakeMicrophone() }
    let next = Box(0)
    let callBox = Box<[FakeCallSound]>([])
    let failureBox = Box<[MeetingTrackKind]>([])
    let (failureSignal, failureContinuation) = AsyncStream<MeetingTrackKind>.makeStream()
    let clock = Clock()
    let segments = Segments()
    let reopenGate = Gate()
    let releases = ReleaseTimer()
    var sources = MeetingRecorder.Sources(
      makeMicrophone: {
        defer { next.value += 1 }
        return microphones[min(next.value, microphones.count - 1)]
      },
      makeCallSound: { handler, _, onReport in
        guard callSupported else { return nil }
        let fake = FakeCallSound(handler: handler, onReport: onReport)
        fake.startError = callStartError
        fake.startHold = callStartHold
        callBox.value.append(fake)
        return fake
      },
      hostTime: { clock.now.withLock { $0 } },
      reopenDelay: { await reopenGate.pass() })
    sources.releaseScheduler = releases.scheduler
    let meetingID = UUID()
    let recorder = MeetingRecorder(
      configuration: .init(
        meetingID: meetingID, folder: folder, captureCallSound: callSound,
        microphoneUID: "Chosen", inputChannelByDeviceUID: [:]),
      sources: sources,
      onSegment: { track, info in segments.list.withLock { $0.append((track, info)) } },
      onFailure: { track, _ in
        failureBox.value.append(track)
        failureContinuation.yield(track)
      },
      onCallSoundReport: onCallSoundReport)
    return Rig(
      meetingID: meetingID, recorder: recorder, microphones: microphones, callBox: callBox,
      clock: clock,
      segments: segments, failureBox: failureBox, failureSignal: failureSignal,
      reopenGate: reopenGate, folder: folder, releases: releases)
  }

  /// Delivers `seconds` of microphone audio as if it arrived now (after advancing the clock by
  /// its duration plus `late`).
  private func speak(_ mic: FakeMicrophone, _ clock: Clock, seconds: Double, late: Double = 0) {
    clock.advance(seconds: seconds + late)
    mic.onSamples?([Float](repeating: 0.1, count: Int(seconds * 16_000)), 0.2)
  }

  // MARK: - Start and stop

  @Test("the call-sound tap starts off the main thread, so a macOS prompt never freezes the app")
  func callSoundStartsOffMain() async throws {
    let rig = try rig()
    let result = try await rig.recorder.start()
    #expect(result.callSound == .captured)
    #expect(rig.calls().first?.startedOnMainThread == false)
    await rig.recorder.stop()
  }

  @Test("a stop while the call-sound tap waits on macOS ends the start and stops the late tap")
  func stopWhileCallSoundStarts() async throws {
    // The tap's start is held, as macOS holds it while its prompt is open.
    let hold = DispatchSemaphore(value: 0)
    let rig = try rig(callStartHold: hold)
    let start = Task { @MainActor in try await rig.recorder.start() }
    await MeetingCoordinatorTests.eventually("tap created") { !rig.calls().isEmpty }
    let call = try #require(rig.calls().first)
    let entered = await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        continuation.resume(returning: call.startEntered.wait(timeout: .now() + 10))  // deadline-fallback: around the start signal
      }
    }
    #expect(entered == .success)
    call.emitOnStart = [Float](repeating: 0.2, count: 16_000)
    call.emitOnStop = [Float](repeating: 0.2, count: 16_000)
    call.summary = CallSoundSummary(outputTransport: "bluetooth", configuredRateHz: 24_000)
    // The main actor is free while the tap waits: the stop runs now, and closes the call file.
    let report = await rig.recorder.stop()
    #expect(report.callSound != nil, "Stop owns the pending call-sound file")
    #expect(report.callSoundSummary == nil, "#4121: no summary for a start Stop beat")
    hold.signal()
    await #expect(throws: (any Error).self) { try await start.value }
    #expect(call.stopCount == 1, "the tap that started after the stop is stopped")
    #expect(await rig.recorder.stop().callSoundSummary == nil, "the late start changes no report")
    #expect(rig.segments.of(.callSound).allSatisfy { $0.frameCount == 0 },
      "no audio the late tap delivered is written after Stop")
    #expect(rig.segments.of(.callSound).reduce(0) { $0 + $1.frameCount } == 0)
  }

  @Test("a quit while the call-sound tap waits on macOS closes the pending file and drops late audio")
  func quitWhileCallSoundStarts() async throws {
    let hold = DispatchSemaphore(value: 0)
    let rig = try rig(callStartHold: hold)
    let start = Task { @MainActor in try await rig.recorder.start() }
    await MeetingCoordinatorTests.eventually("tap created") { !rig.calls().isEmpty }
    let call = try #require(rig.calls().first)
    let entered = await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        continuation.resume(returning: call.startEntered.wait(timeout: .now() + 10))  // deadline-fallback: around the start signal
      }
    }
    #expect(entered == .success)
    call.emitOnStart = [Float](repeating: 0.2, count: 16_000)
    call.emitOnStop = [Float](repeating: 0.2, count: 16_000)
    call.summary = CallSoundSummary(outputTransport: "bluetooth", configuredRateHz: 24_000)
    let report = rig.recorder.stopForQuit(deadline: .now() + 2)
    #expect(report.callSound == .finalized, "the quit closes the pending call-sound file")
    #expect(report.callSoundSummary == nil, "#4121: no summary for a start Quit beat")
    hold.signal()
    await #expect(throws: (any Error).self) { try await start.value }
    #expect(call.stopCount == 1)
    #expect(
      rig.recorder.stopForQuit(deadline: .now() + 2).callSoundSummary == nil,
      "the late start changes no report")
    #expect(rig.segments.of(.callSound).reduce(0) { $0 + $1.frameCount } == 0)
  }

  @Test("ServiceRestarted while call sound starts releases the committed meeting mic immediately and preserves failure reason")
  func serviceRestartWhileCallSoundStartsReleasesCommittedMicImmediately() async throws {
    let hold = DispatchSemaphore(value: 0)
    defer { hold.signal() }
    let rig = try rig(callStartHold: hold)
    let start = Task { @MainActor in try await rig.recorder.start() }
    await MeetingCoordinatorTests.eventually("tap created") { !rig.calls().isEmpty }
    let mic = try #require(rig.microphones.first)
    #expect(mic.stopCount == 0)
    rig.recorder.handleAudioServiceRestarted()
    #expect(mic.stopCount == 1)
    speak(mic, rig.clock, seconds: 0.5)
    hold.signal()
    await #expect(throws: MeetingRecorder.RecorderError.microphoneUnavailable("audio_service_restarted")) {
      _ = try await start.value
    }
    #expect(mic.stopCount == 1 && rig.segments.of(.microphone).reduce(0) { $0 + $1.frameCount } == 0)
  }

  @Test("start then stop records both tracks to finished files and reports both finalized")
  func startStopRecordsBothTracks() async throws {
    let r = try rig()
    let result = try await r.recorder.start()
    #expect(
      result
        == .init(
          microphone: .captured, callSound: .captured,
          echoProvenance: MeetingRecorder.echoProvenance))
    #expect(r.recorder.boundMicrophoneUID == "BuiltInMicrophoneDevice")
    #expect(r.microphones[0].openTargets == ["Chosen"])
    speak(r.microphones[0], r.clock, seconds: 1)
    let call = [Float](repeating: 0.2, count: 16_000)
    call.withUnsafeBufferPointer { r.calls()[0].handler($0, r.recorder.anchor, false) }
    let report = await r.recorder.stop()
    // #4355 PR B: the echo summary is frozen at stop; every microphone sample was offered.
    let echo = try #require(report.echoSummary)
    #expect(echo.eligibleSamples == 16_000)
    #expect(
      report
        == .init(
          microphone: .finalized, callSound: .finalized, callSoundSummary: CallSoundSummary(),
          echoSummary: echo))
    #expect(r.segments.of(.microphone).map(\.frameCount) == [16_000])
    #expect(r.segments.of(.callSound).map(\.frameCount) == [16_000])
    #expect(r.microphones[0].stopCount == 1)
    #expect(r.calls()[0].stopCount == 1)
    #expect(await r.recorder.stop() == report, "a second stop returns the first report")
    await #expect(throws: MeetingRecorder.RecorderError.alreadyStarted) {
      _ = try await r.recorder.start()
    }
  }

  /// #4601: a microphone that did not answer reaches the coordinator as itself (so the meeting
  /// shows the stuck-microphone notice); any other open failure stays the generic error.
  @Test("a not-responding open passes its error on; a status-60 near miss stays generic")
  func notRespondingOpenErrorIsPassedOn() async throws {
    let stuck = try rig(callSound: false)
    stuck.microphones[0].openError = AudioError.microphoneNotResponding(
      source: "HALDeviceInputSource.prepare.timed_out")
    var passedOn = false
    do { _ = try await stuck.recorder.start() } catch let error as AudioError {
      passedOn = MicrophoneStartFailure.isNotResponding(error)
    }
    #expect(passedOn)

    let nearMiss = try rig(callSound: false)
    nearMiss.microphones[0].openError = AudioError.formatCreationFailed(
      source: "HALDeviceInputSource.prepare.init", osStatus: 60)
    await #expect(throws: MeetingRecorder.RecorderError.self) {
      _ = try await nearMiss.recorder.start()
    }
  }

  @Test("a microphone that fails to open is released, its file closed, and nothing is recorded")
  func microphoneFailureReleasesEverything() async throws {
    let r = try rig()
    r.microphones[0].openError = AudioError.formatCreationFailed(source: "test")
    await #expect(throws: (any Error).self) { _ = try await r.recorder.start() }
    #expect(r.microphones[0].stopCount == 1)
    #expect(r.microphones[0].onSamples == nil)
    #expect(r.calls().isEmpty, "call sound never starts without a microphone")
    #expect(try FileManager.default.contentsOfDirectory(atPath: r.folder.path).isEmpty)
  }

  @Test("a quit stops the committed microphone without waiting and closes both files")
  func quitStopsCommittedMicrophoneAndClosesFiles() async throws {
    let r = try rig()
    _ = try await r.recorder.start()
    speak(r.microphones[0], r.clock, seconds: 0.5)
    let call = [Float](repeating: 0.2, count: 8_000)
    call.withUnsafeBufferPointer { r.calls()[0].handler($0, r.recorder.anchor, false) }
    let report = r.recorder.stopForQuit(deadline: .now() + 2)
    #expect(r.microphones[0].stopCount == 1)
    #expect(r.calls()[0].stopCount == 1)
    #expect(report.microphone == .finalized)
    #expect(report.callSound == .finalized)
    #expect(report.echoSummary?.eligibleSamples == 8_000)
  }

  @Test("a quit while the microphone is opening stops it immediately, once")
  func quitDuringOpenStopsTheOpeningMicrophone() async throws {
    let r = try rig()
    let gate = Gate()
    r.microphones[0].openGate = gate
    let start = Task { try await r.recorder.start() }
    defer { gate.open() }
    #expect(await gate.waitUntilParked(), "the fake was never entered")
    let report = r.recorder.stopForQuit(deadline: .now() + 2)
    #expect(r.microphones[0].stopCount == 1, "the opening microphone was reached immediately")
    #expect(report.microphone == .finalized)
    gate.open()
    await #expect(throws: (any Error).self) { _ = try await start.value }
    #expect(r.microphones[0].stopCount == 1, "stopped once, not again by the late open")
  }

  @Test("service restart while opening cancels the opening microphone and fails start cleanly")
  func serviceRestartDuringOpenCancelsAndFailsStart() async throws {
    let r = try rig()
    let gate = Gate()
    r.microphones[0].openGate = gate
    r.microphones[0].openError = CancellationError()
    defer { gate.open() }
    let start = Task { try await r.recorder.start() }
    #expect(await gate.waitUntilParked(), "the fake was never entered")
    r.recorder.handleAudioServiceRestarted()
    #expect(r.microphones[0].stopCount == 1, "opening microphone stopped immediately on restart")
    gate.open()
    await #expect(throws: MeetingRecorder.RecorderError.microphoneUnavailable("audio_service_restarted")) {
      _ = try await start.value
    }
    #expect(r.microphones[0].stopCount == 1 && r.calls().isEmpty && r.failures().isEmpty)
  }

  @Test("a stop while the microphone is opening ends the start and the late open is released")
  func stopDuringOpen() async throws {
    let r = try rig()
    let gate = Gate()
    r.microphones[0].openGate = gate
    let start = Task { try await r.recorder.start() }
    defer { gate.open() }
    #expect(await gate.waitUntilParked(), "the fake was never entered")
    let report = await r.recorder.stop()
    gate.open()
    await #expect(throws: MeetingRecorder.RecorderError.stoppedDuringStart) {
      _ = try await start.value
    }
    #expect(r.microphones[0].stopCount == 1)
    #expect(r.microphones[0].onSamples == nil, "no live source is left installed")
    #expect(report.microphone == .finalized)
    #expect(r.calls().isEmpty)
  }

  @Test("a stop while delivery is starting ends the start and releases the source")
  func stopDuringBeginDelivery() async throws {
    let r = try rig()
    let gate = Gate()
    r.microphones[0].beginGate = gate
    let start = Task { try await r.recorder.start() }
    defer { gate.open() }
    #expect(await gate.waitUntilParked(), "the fake was never entered")
    await r.recorder.stop()
    gate.open()
    await #expect(throws: MeetingRecorder.RecorderError.stoppedDuringStart) {
      _ = try await start.value
    }
    #expect(r.microphones[0].stopCount == 1)
    #expect(r.microphones[0].onSamples == nil)
  }

  @Test("a microphone lost while opening fails the start and is released, never reported captured")
  func lossDuringOpenFailsStart() async throws {
    let r = try rig()
    let gate = Gate()
    r.microphones[0].openGate = gate
    defer { gate.open() }
    let start = Task { try await r.recorder.start() }
    #expect(await gate.waitUntilParked(), "the fake was never entered")
    r.microphones[0].onInterrupted?(.deviceRemoved)
    gate.open()
    await #expect(throws: MeetingRecorder.RecorderError.microphoneUnavailable("device_removed")) {
      _ = try await start.value
    }
    #expect(r.microphones[0].stopCount == 1)
    #expect(r.calls().isEmpty)
  }

  @Test("a microphone that stalls while delivery starts fails the start and is released")
  func stallDuringDeliveryFailsStart() async throws {
    let r = try rig()
    let gate = Gate()
    r.microphones[0].beginGate = gate
    defer { gate.open() }
    let start = Task { try await r.recorder.start() }
    #expect(await gate.waitUntilParked(), "the fake was never entered")
    r.microphones[0].onStalled?()
    gate.open()
    await #expect(throws: MeetingRecorder.RecorderError.microphoneUnavailable("no_buffers")) {
      _ = try await start.value
    }
    #expect(r.microphones[0].stopCount == 1)
    #expect(r.microphones[0].onSamples == nil)
  }

  /// Feeds two 100 ms runs of steady 0.25 through a real pipeline into the recorder's call
  /// writer, the second starting `gapMs` after the first ends, and returns the read-back track.
  private func callTrack(gapMs: Double) async throws -> [Float] {
    let r = try rig(callSound: true)
    _ = try await r.recorder.start()
    let pipeline = CallSoundPipeline(onSamples: r.calls()[0].handler)
    try pipeline.configure(.init(sampleRate: 48_000))
    pipeline.setAccepting(true)
    let anchor = r.recorder.anchor
    for startSeconds in [0.0, 0.1 + gapMs / 1_000] {
      var samples = [Float](repeating: 0.25, count: 4_800)
      let list = AudioBufferList.allocate(maximumBuffers: 1)
      samples.withUnsafeMutableBufferPointer { memory in
        list[0] = AudioBuffer(
          mNumberChannels: 1, mDataByteSize: UInt32(memory.count * 4),
          mData: UnsafeMutableRawPointer(memory.baseAddress))
        pipeline.ingest(
          UnsafePointer(list.unsafeMutablePointer),
          hostTime: anchor + CallSoundPipeline.ticks(seconds: startSeconds))
      }
      free(list.unsafeMutablePointer)
    }
    pipeline.drain()
    pipeline.finishRun()
    await r.recorder.stop()
    let files = r.segments.of(.callSound).map {
      (r.folder.appendingPathComponent($0.fileName), $0.startMs)
    }
    let audio = MeetingTrackAudio(files: files)
    return try audio.read(from: 0, count: audio.endSample)
  }

  @Test(
    "a call-sound break the pipeline detects (over 4 ms) stays on disk at its true place",
    arguments: [4.5, 5.0, 50.0])
  func callSoundBreakSurvivesToDisk(gapMs: Double) async throws {
    let track = try await callTrack(gapMs: gapMs)
    let firstRise = try #require(track.firstIndex { $0 >= 0.125 })
    // The second run's rise: the first upward crossing well after the first run ends.
    let searchFrom = firstRise + 1_500
    let secondRise = try #require(
      (searchFrom..<track.count).first { track[$0 - 1] < 0.125 && track[$0] >= 0.125 },
      "no silent break before the second run (gap \(gapMs) ms)")
    let expected = firstRise + 1_600 + Int(gapMs * 16)
    #expect(abs(secondRise - expected) <= 16, "gap \(gapMs) ms: at \(secondRise), expected \(expected)")
  }

  @Test("a call-sound break of 3 ms (within the pipeline's 4 ms tolerance) is joined, by contract")
  func callSoundJitterIsJoined() async throws {
    let track = try await callTrack(gapMs: 3)
    let firstRise = try #require(track.firstIndex { $0 >= 0.125 })
    // 2 × 4,800 frames at 48 kHz: every one of the 3,200 output samples, none held back.
    #expect(track.count == 3_200, "track holds \(track.count) samples")
    try #require(track.count >= firstRise + 3_000)
    #expect(track[(firstRise + 200)..<(firstRise + 3_000)].allSatisfy { $0 >= 0.125 })
  }

  @Test("audio handed over inside delivery start (pre-roll) is not recorded or backdated")
  func preRollIsNotRecorded() async throws {
    let r = try rig(callSound: false)
    r.microphones[0].preRoll = [Float](repeating: 0.3, count: 1_600)
    _ = try await r.recorder.start()
    speak(r.microphones[0], r.clock, seconds: 0.5)
    await r.recorder.stop()
    #expect(r.recorder.microphoneSourceHealth.framesNotAdmitted == 1_600)
    #expect(r.segments.of(.microphone).map(\.frameCount) == [8_000])
  }

  @Test("audio arriving after stop is not recorded")
  func lateSamplesAreNotRecorded() async throws {
    let r = try rig(callSound: false)
    _ = try await r.recorder.start()
    let late = try #require(r.microphones[0].onSamples)
    speak(r.microphones[0], r.clock, seconds: 0.5)
    await r.recorder.stop()
    late([Float](repeating: 0.1, count: 800), 0.1)
    #expect(r.segments.of(.microphone).map(\.frameCount) == [8_000])
    #expect(r.recorder.microphoneSourceHealth.framesNotAdmitted == 800)
  }

  @Test("call sound: off, unsupported and a failed start each say so; a failure is never 'denied'")
  func callSoundStatuses() async throws {
    let off = try rig(callSound: false)
    #expect(try await off.recorder.start().callSound == .off)
    await off.recorder.stop()
    let unsupported = try rig(callSupported: false)
    #expect(try await unsupported.recorder.start().callSound == .unsupported)
    await unsupported.recorder.stop()
    let failed = try rig(callStartError: CocoaError(.featureUnsupported))
    let result = try await failed.recorder.start()
    #expect(result == .init(microphone: .captured, callSound: .failed))
    #expect(await failed.recorder.stop().callSound == nil)
  }

  // DEBUG only: these wait on the recorder's reopen task through a test seam.
  #if DEBUG
  // MARK: - Microphone loss

  @Test("a lost microphone reopens on the system default after the pause, with a counted gap")
  func lostMicrophoneReopensOnDefault() async throws {
    let r = try rig(microphones: 2, callSound: false)
    _ = try await r.recorder.start()
    speak(r.microphones[0], r.clock, seconds: 1)
    r.microphones[0].onInterrupted?(.deviceRemoved)
    #expect(r.microphones[0].stopCount == 1)
    defer { r.reopenGate.open() }
    #expect(await r.reopenGate.waitUntilParked(), "the reopen never paused")
    r.clock.advance(seconds: 3)
    r.reopenGate.open()
    await r.recorder.reopenTaskForTesting?.value
    #expect(r.microphones[1].openTargets == [nil], "reopens on the system default")
    #expect(r.recorder.microphoneSourceHealth.reopens == 1)
    speak(r.microphones[1], r.clock, seconds: 1)
    await r.recorder.stop()
    #expect(r.segments.of(.microphone).count == 2)
    #expect(r.recorder.microphoneHealth?.gaps == 1)
    #expect(r.microphones[1].stopCount == 1)
  }

  /// #4601 §3a: the meeting start gives its microphone open one five-second budget, and a
  /// reopen after a lost microphone is a start of its own with a fresh budget (never the old,
  /// possibly spent one). When this fails, a stuck driver can hold a meeting start too long, or
  /// a reopen fails at once on a deadline that ran out long ago.
  @Test("a meeting start and its reopen each give the microphone their own start budget")
  func startAndReopenEachGetABudget() async throws {
    let r = try rig(microphones: 2, callSound: false)
    let before = ContinuousClock.now
    _ = try await r.recorder.start()
    let startDeadline = try #require(r.microphones[0].openDeadlines.first)
    #expect(startDeadline >= MicrophoneStartBudget.deadline(from: before))
    #expect(startDeadline <= MicrophoneStartBudget.deadline(from: .now))

    r.microphones[0].onInterrupted?(.deviceRemoved)
    defer { r.reopenGate.open() }
    #expect(await r.reopenGate.waitUntilParked(), "the reopen never paused")
    let beforeReopen = ContinuousClock.now
    r.reopenGate.open()
    await r.recorder.reopenTaskForTesting?.value

    let reopenDeadline = try #require(r.microphones[1].openDeadlines.first)
    #expect(reopenDeadline >= MicrophoneStartBudget.deadline(from: beforeReopen))
    #expect(reopenDeadline > startDeadline)
    await r.recorder.stop()
  }

  @Test("a microphone back within 1.5 s keeps its gap: the reopened audio starts where it arrived")
  func quickReopenKeepsTheGap() async throws {
    let r = try rig(microphones: 2, callSound: false)
    let observed = Observed()
    r.recorder.liveSamples = observed.observer
    _ = try await r.recorder.start()
    speak(r.microphones[0], r.clock, seconds: 1)
    r.microphones[0].onInterrupted?(.deviceRemoved)
    defer { r.reopenGate.open() }
    #expect(await r.reopenGate.waitUntilParked(), "the reopen never paused")
    // Back half a second later: under the writer's 1.5 s jitter allowance, so only the
    // recorder knows this audio does not continue the first stretch. The new device's
    // pre-roll arrives before admission and is refused; it must not use up the run break.
    r.microphones[1].preRoll = [Float](repeating: 0.1, count: 800)
    r.clock.advance(seconds: 0.5)
    r.reopenGate.open()
    await r.recorder.reopenTaskForTesting?.value
    speak(r.microphones[1], r.clock, seconds: 1)
    speak(r.microphones[1], r.clock, seconds: 1)
    await r.recorder.stop()
    let segments = r.segments.of(.microphone)
    #expect(segments.count == 2)
    #expect(segments.first?.startMs == 0)
    // Dropped stretch 1,000..<1,500 ms stays a gap; the second run is not pulled back to 1 s.
    #expect(abs((segments.last?.startMs ?? 0) - 1_500) <= 1, "\(segments.map(\.startMs))")
    #expect(segments.last?.frameCount == 32_000, "the run break is taken once, not per buffer")
    #expect(r.recorder.microphoneHealth?.gaps == 1)
    #expect(r.recorder.microphoneSourceHealth.framesNotAdmitted == 800, "the pre-roll was refused")
    // #4248: live words get the same chunks through the hold, the run break included.
    let infos = observed.infos(of: .microphone)
    #expect(infos.filter(\.sourceBreak).count == 1, "the reopen's run break reaches live words once")
    #expect(infos.first?.acquired.hostTicks == r.recorder.anchor, "original capture time, never restamped")
    #expect(observed.of(.microphone).count == 48_000)
  }

  @Test("a microphone that stops delivering while recording is replaced and the stall counted")
  func stallWhileRecordingReopens() async throws {
    let r = try rig(microphones: 2, callSound: false)
    _ = try await r.recorder.start()
    r.microphones[0].onStalled?()
    #expect(r.microphones[0].stopCount == 1)
    defer { r.reopenGate.open() }
    #expect(await r.reopenGate.waitUntilParked(), "the reopen never paused")
    r.reopenGate.open()
    await r.recorder.reopenTaskForTesting?.value
    #expect(r.recorder.microphoneSourceHealth.stalls == 1)
    #expect(r.recorder.microphoneSourceHealth.reopens == 1)
    #expect(r.microphones[1].openTargets == [nil])
    await r.recorder.stop()
  }

  @Test("a stop during the reopen pause cancels the reopen: no microphone opens again")
  func stopCancelsReopen() async throws {
    let r = try rig(microphones: 2, callSound: false)
    _ = try await r.recorder.start()
    r.microphones[0].onInterrupted?(.engineLost)
    defer { r.reopenGate.open() }
    #expect(await r.reopenGate.waitUntilParked(), "the reopen never paused")
    let reopen = r.recorder.reopenTaskForTesting
    await r.recorder.stop()
    r.reopenGate.open()
    await reopen?.value
    #expect(r.microphones[1].openTargets.isEmpty)
  }

  @Test("service restart while running or reopening cancels pending open/reopen and reopens on default")
  func serviceRestartDuringRunningAndReopenCancelsAndReopens() async throws {
    let r = try rig(microphones: 3, callSound: false)
    let reopenOpenGate = Gate()
    r.microphones[1].openGate = reopenOpenGate
    r.microphones[1].openError = CancellationError()
    defer {
      r.reopenGate.open()
      reopenOpenGate.open()
    }
    _ = try await r.recorder.start()
    r.recorder.handleAudioServiceRestarted()
    #expect(r.microphones[0].stopCount == 1)
    #expect(await r.reopenGate.waitUntilParked())
    r.reopenGate.open()
    #expect(await reopenOpenGate.waitUntilParked())
    let supersededReopen = r.recorder.reopenTaskForTesting
    r.recorder.handleAudioServiceRestarted()
    #expect(r.microphones[1].stopCount == 1)
    reopenOpenGate.open()
    await supersededReopen?.value
    await r.recorder.reopenTaskForTesting?.value
    #expect(r.microphones[1].stopCount == 1 && r.microphones[2].openTargets == [nil])
    #expect(r.recorder.microphoneSourceHealth.reopens == 1 && r.recorder.microphoneSourceHealth.reopenFailures == 0 && r.failures().isEmpty)
    await r.recorder.stop()
  }
  #endif

  // MARK: - Writer outcomes

  @Test(
    "a microphone file failure is reported once, and stop reports it failed",
    .timeLimit(.minutes(1)))
  func writerFailureReportedOnce() async throws {
    let folder = try MeetingAudioFixture.folder("MeetingRecorderTests")
    let r = try rig(callSound: false, folder: folder)
    _ = try await r.recorder.start()
    // Unlistable folder: the writer cannot tell which indexes are free (C2a).
    try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: folder.path)
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    }
    speak(r.microphones[0], r.clock, seconds: 0.5)
    speak(r.microphones[0], r.clock, seconds: 0.5)
    let report = await r.recorder.stop()
    #expect(report.microphone == .failed)
    // The failure reaches the owner through a MainActor hop; wait for that signal.
    var failures = r.failureSignal.makeAsyncIterator()
    #expect(await failures.next() == .microphone)
    #expect(r.failures() == [.microphone])
  }

  @Test("quit stops the microphone first and closes both files against one deadline")
  func quitStopsSourcesThenCloses() async throws {
    let r = try rig()
    _ = try await r.recorder.start()
    speak(r.microphones[0], r.clock, seconds: 0.5)
    let report = r.recorder.stopForQuit(deadline: .now() + .seconds(5))
    #expect(r.microphones[0].stopCount == 1)
    #expect(r.calls()[0].stopCount == 1)
    let echo = try #require(report.echoSummary)
    #expect(echo.eligibleSamples == 8_000)
    #expect(
      report
        == .init(
          microphone: .finalized, callSound: .finalized, callSoundSummary: CallSoundSummary(),
          echoSummary: echo))
    #expect(r.segments.of(.microphone).map(\.frameCount) == [8_000])
  }

  // MARK: - Timing (R27)

  @Test("a late burst within 1.5 s stays contiguous; a longer stall starts a segment at its time")
  func arrivalTimingRules() async throws {
    let r = try rig(callSound: false)
    _ = try await r.recorder.start()
    let mic = r.microphones[0]
    speak(mic, r.clock, seconds: 1)  // stamped 0 s
    speak(mic, r.clock, seconds: 1, late: 0.3)  // arrives 0.3 s late: same segment
    speak(mic, r.clock, seconds: 1, late: 3)  // a 3 s stall: new segment
    await r.recorder.stop()
    let segments = r.segments.of(.microphone)
    #expect(segments.map(\.frameCount) == [32_000, 16_000])
    #expect(segments.first?.startMs == 0)
    #expect(abs((segments.last?.startMs ?? 0) - 5_300) <= 1)
    #expect(r.recorder.microphoneHealth?.gaps == 1)
  }

  @Test("150 steady 0.1 s chunks stay one contiguous segment with nothing dropped")
  func longSteadyProgression() async throws {
    let r = try rig(callSound: false)
    _ = try await r.recorder.start()
    // 15 s: within the writer's 20 s handoff, since this test hands audio over instantly.
    for _ in 0..<150 { speak(r.microphones[0], r.clock, seconds: 0.1) }
    await r.recorder.stop()
    let segments = r.segments.of(.microphone)
    #expect(segments.map(\.frameCount) == [240_000])
    #expect(segments.first?.startMs == 0)
    #expect(r.recorder.microphoneHealth?.gaps == 0)
    #expect(r.recorder.microphoneHealth?.droppedFrames == 0)
  }

  // MARK: - Live samples (#3973)

  /// What the live observer saw, copied during each call (the pointer is borrowed).
  final class Observed: Sendable {
    let chunks = OSAllocatedUnfairLock<[(MeetingTrackKind, [Float])]>(initialState: [])
    let infos = OSAllocatedUnfairLock<[(MeetingTrackKind, MeetingReleasedChunk)]>(initialState: [])
    func infos(of track: MeetingTrackKind) -> [MeetingReleasedChunk] {
      infos.withLock { $0.filter { $0.0 == track }.map(\.1) }
    }
    func of(_ track: MeetingTrackKind) -> [Float] {
      chunks.withLock { $0.filter { $0.0 == track }.flatMap(\.1) }
    }
    var count: Int { chunks.withLock { $0.count } }
    var observer: MeetingRecorder.LiveSamplesObserver {
      { [self] track, samples, info in
        let copy = Array(samples)  // inside the borrow, before anything else
        chunks.withLock { $0.append((track, copy)) }
        infos.withLock { $0.append((track, info)) }
      }
    }
  }

  /// Distinct, position-revealing patterns per track (exact in 16-bit PCM to within 1e-3).
  private static func micPattern(_ count: Int, from start: Int = 0) -> [Float] {
    (0..<count).map { Float((start + $0) % 800) / 1_000 + 0.05 }
  }
  private static func callPattern(_ count: Int, from start: Int = 0) -> [Float] {
    (0..<count).map { -Float((start + $0) % 600) / 1_000 - 0.05 }
  }

  private func speak(_ mic: FakeMicrophone, _ clock: Clock, _ samples: [Float]) {
    clock.advance(seconds: Double(samples.count) / 16_000)
    mic.onSamples?(samples, 0.2)
  }

  private func play(_ r: Rig, _ samples: [Float]) {
    samples.withUnsafeBufferPointer { r.calls()[0].handler($0, r.recorder.anchor, false) }
  }

  /// The track as saved by the real writer, from its segment files.
  private func saved(_ r: Rig, _ track: MeetingTrackKind) throws -> [Float] {
    let files = r.segments.of(track).map {
      (r.folder.appendingPathComponent($0.fileName), $0.startMs)
    }
    let audio = MeetingTrackAudio(files: files)
    return try audio.read(from: 0, count: audio.endSample)
  }

  private static func same(_ a: [Float], _ b: [Float]) -> Bool {
    a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) < 1e-3 }
  }

  @Test("an observer set before start sees each track's recorded samples, after the writer")
  func liveSamplesSeeBothTracks() async throws {
    let r = try rig()
    let observed = Observed()
    r.recorder.liveSamples = observed.observer
    _ = try await r.recorder.start()
    let mic = Self.micPattern(8_000)
    let call = Self.callPattern(8_000)
    speak(r.microphones[0], r.clock, mic)
    play(r, call)
    await r.recorder.stop()
    #expect(observed.of(.microphone) == mic, "exact microphone samples, microphone identity")
    #expect(observed.of(.callSound) == call, "exact call samples, call identity")
    #expect(Self.same(try saved(r, .microphone), mic))
    #expect(Self.same(try saved(r, .callSound), call))
  }

  @Test("recording with a copy-only observer saves exactly what recording without one saves")
  func liveSamplesLeaveRecordingUnchanged() async throws {
    var results: [(report: MeetingRecorder.StopReport, mic: [Float], call: [Float])] = []
    for observe in [false, true] {
      let r = try rig()
      let observed = Observed()
      if observe { r.recorder.liveSamples = observed.observer }
      _ = try await r.recorder.start()
      speak(r.microphones[0], r.clock, Self.micPattern(4_000))
      play(r, Self.callPattern(4_000))
      speak(r.microphones[0], r.clock, Self.micPattern(4_000, from: 4_000))
      let report = await r.recorder.stop()
      results.append((report, try saved(r, .microphone), try saved(r, .callSound)))
      #expect(observe == (observed.count == 3), "the observer saw every chunk only when set")
    }
    #expect(results[0].report == results[1].report)
    #expect(results[0].mic == results[1].mic && results[0].call == results[1].call)
    #expect(Self.same(results[0].mic, Self.micPattern(8_000)), "control: real audio was saved")
  }

  @Test("the observer copies inside the call: reusing the producer's buffer changes nothing")
  func liveSamplesBorrowedStorage() async throws {
    let r = try rig(callSound: true)
    let observed = Observed()
    r.recorder.liveSamples = observed.observer
    _ = try await r.recorder.start()
    let original = Self.callPattern(4_000)
    // One producer-owned buffer, as the capture thread has: handed over, then reused in place.
    let buffer = UnsafeMutableBufferPointer<Float>.allocate(capacity: original.count)
    defer { buffer.deallocate() }
    _ = buffer.initialize(from: original)
    let handler = r.calls()[0].handler
    handler(UnsafeBufferPointer(buffer), r.recorder.anchor, false)
    // The next chunk overwrites the same memory the recorder was just given.
    buffer.update(repeating: 0.9)
    #expect(buffer.allSatisfy { $0 == 0.9 }, "control: the handed-over memory was overwritten")
    await r.recorder.stop()
    #expect(observed.of(.callSound) == original, "the observer copied during the call")
    #expect(Self.same(try saved(r, .callSound), original), "the writer copied during the call")
  }

  /// #3973 UAT crash (2026-10-25, SIGBUS on the call-sound tap thread's stack guard): every
  /// delivery read the observer out of the lock's generic storage, and the Debug build wrapped it
  /// in one more reabstraction thunk each time, so after about 5,500 call chunks one call of it
  /// overflowed the tap thread's stack. The depth of a delivery must not grow with deliveries.
  ///
  /// #4517: deliveries run on the writer's dispatch queue, which may hop between worker threads,
  /// so a raw stack address differs by thread. Depth is measured from the running thread's own
  /// stack top, and a small spread is allowed for the queue's entry frames. The #3973 growth was
  /// about 95 bytes per chunk (5,500 chunks filled a 512 KB stack), so 2,000 chunks would grow it
  /// by well over 64 KB, far beyond `allowedSpread`.
  @Test("the live-samples observer is called at the same stack depth on every chunk")
  func liveSamplesDepthStaysFlat() async throws {
    let r = try rig(callSound: true)
    let depths = OSAllocatedUnfairLock(initialState: [Int]())
    r.recorder.liveSamples = { track, _, _ in
      guard track == .callSound else { return }
      // Bytes between this thread's stack top and a local: how deep this call runs (cheap on
      // every chunk; the stack grows down from `pthread_get_stackaddr_np`).
      var marker = 0
      let here = withUnsafeMutablePointer(to: &marker) { Int(bitPattern: $0) }
      let top = Int(bitPattern: pthread_get_stackaddr_np(pthread_self()))
      depths.withLock { $0.append(top - here) }
    }
    _ = try await r.recorder.start()
    let chunk = [Float](repeating: 0.1, count: 160)
    let handler = r.calls()[0].handler
    for _ in 0..<2_000 {
      chunk.withUnsafeBufferPointer { handler($0, r.recorder.anchor, false) }
    }
    await r.recorder.stop()
    let seen = depths.withLock { $0 }
    #expect(seen.count == 2_000, "control: every chunk reached the observer")
    let allowedSpread = 4_096
    let spread = (seen.max() ?? 0) - (seen.min() ?? 0)
    #expect(
      spread <= allowedSpread,
      "stack depth ranged \(seen.min() ?? -1)...\(seen.max() ?? -1) bytes; first \(seen.first ?? -1), last \(seen.last ?? -1)"
    )
  }

  /// #4248: the microphone reaches the observer when its silence hold releases it, so audio
  /// still held when the observer detaches is never delivered.
  @Test("detaching the observer stops deliveries while both tracks keep recording")
  func liveSamplesDetach() async throws {
    let r = try rig()
    let observed = Observed()
    r.recorder.liveSamples = observed.observer
    _ = try await r.recorder.start()
    let first = Self.micPattern(4_000)
    speak(r.microphones[0], r.clock, first)
    r.recorder.liveSamples = nil
    let second = Self.micPattern(4_000, from: 4_000)
    speak(r.microphones[0], r.clock, second)
    play(r, Self.callPattern(4_000))
    await r.recorder.stop()
    #expect(observed.of(.microphone).isEmpty, "still held when the observer detached")
    #expect(observed.of(.callSound).isEmpty)
    #expect(Self.same(try saved(r, .microphone), first + second), "recording continued, contiguous")
    #expect(Self.same(try saved(r, .callSound), Self.callPattern(4_000)))
  }

  @Test("pre-roll handed over during delivery start never reaches the observer")
  func liveSamplesSkipPreRoll() async throws {
    let r = try rig(callSound: false)
    r.microphones[0].preRoll = [Float](repeating: 0.7, count: 1_600)
    let observed = Observed()
    r.recorder.liveSamples = observed.observer
    _ = try await r.recorder.start()
    let spoken = Self.micPattern(8_000)
    speak(r.microphones[0], r.clock, spoken)
    await r.recorder.stop()
    #expect(r.recorder.microphoneSourceHealth.framesNotAdmitted == 1_600, "control: pre-roll arrived")
    #expect(observed.of(.microphone) == spoken)
  }

  #if DEBUG  // waits on the recorder's DEBUG-only reopen task
  @Test("after a microphone reopen the observer follows the new source and ignores the old one")
  func liveSamplesFollowReopen() async throws {
    let r = try rig(microphones: 2, callSound: false)
    let observed = Observed()
    r.recorder.liveSamples = observed.observer
    _ = try await r.recorder.start()
    let stale = try #require(r.microphones[0].onSamples)
    let before = Self.micPattern(4_000)
    speak(r.microphones[0], r.clock, before)
    r.microphones[0].onInterrupted?(.deviceRemoved)
    defer { r.reopenGate.open() }
    #expect(await r.reopenGate.waitUntilParked(), "the reopen never paused")
    r.clock.advance(seconds: 3)
    r.reopenGate.open()
    await r.recorder.reopenTaskForTesting?.value
    #expect(r.recorder.microphoneSourceHealth.reopens == 1)
    // The old source's callback, still held by a capture thread, delivers late audio.
    stale([Float](repeating: 0.6, count: 800), 0.1)
    let after = Self.micPattern(4_000, from: 4_000)
    speak(r.microphones[1], r.clock, after)
    await r.recorder.stop()
    #expect(observed.of(.microphone) == before + after, "old source refused, new source observed")
    #expect(r.segments.of(.microphone).map(\.frameCount) == [4_000, 4_000])
  }

  #endif

  @Test("stop, quit and a failed start end deliveries for good, late call audio included")
  func liveSamplesEndWithTheRecorder() async throws {
    // Stop: the call tap's stop tail is written, so live words get it from the writer (#4355);
    // a late microphone callback and call audio after the files closed are not observed.
    do {
      let r = try rig()
      let observed = Observed()
      r.recorder.liveSamples = observed.observer
      _ = try await r.recorder.start()
      r.calls()[0].emitOnStop = Self.callPattern(1_600)
      let late = try #require(r.microphones[0].onSamples)
      speak(r.microphones[0], r.clock, Self.micPattern(1_600))
      await r.recorder.stop()
      late(Self.micPattern(800), 0.1)
      play(r, Self.callPattern(800))
      #expect(observed.count == 2, "the microphone chunk and the written call stop tail")
      #expect(observed.of(.callSound) == Self.callPattern(1_600), "the stop tail, as written")
      r.recorder.liveSamples = observed.observer
      #expect(r.recorder.liveSamples == nil, "cannot be set again after Stop")
    }
    // Quit: the same, through the synchronous path.
    do {
      let r = try rig()
      let observed = Observed()
      r.recorder.liveSamples = observed.observer
      _ = try await r.recorder.start()
      r.calls()[0].emitOnStop = Self.callPattern(1_600)
      speak(r.microphones[0], r.clock, Self.micPattern(1_600))
      _ = r.recorder.stopForQuit(deadline: .now() + .seconds(5))
      play(r, Self.callPattern(800))
      #expect(observed.count == 2, "the microphone chunk and the written call stop tail")
      #expect(r.recorder.liveSamples == nil)
    }
    // Failed start: nothing was recorded and the observer is gone.
    do {
      let r = try rig()
      r.microphones[0].openError = AudioError.formatCreationFailed(source: "test")
      let observed = Observed()
      r.recorder.liveSamples = observed.observer
      await #expect(throws: (any Error).self) { _ = try await r.recorder.start() }
      #expect(r.recorder.liveSamples == nil && observed.count == 0)
      r.recorder.liveSamples = observed.observer
      #expect(r.recorder.liveSamples == nil, "cannot be set again after a failed start")
    }
  }

  // MARK: - Real microphone

  nonisolated static func authorizedBuiltInMicrophoneUID() -> String? {
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return nil }
    guard case .success(let candidates, _) = AudioDeviceEnumerator.inputDeviceSnapshot()
    else { return nil }
    return candidates.first {
      $0.rawTransport == kAudioDeviceTransportTypeBuiltIn && !$0.uid.isEmpty
    }?.uid
  }

  @Test(
    "the real recorder writes a readable, non-silent microphone file from the built-in mic",
    .tags(.realBoundary),
    .enabled(if: MeetingRecorderTests.authorizedBuiltInMicrophoneUID() != nil),
    .timeLimit(.minutes(1)), .realBoundaryRun)
  func realRecorderWritesReadableFile() async throws {
    let uid = try #require(Self.authorizedBuiltInMicrophoneUID())
    let folder = try MeetingAudioFixture.folder("MeetingRecorderTests-real")
    let segments = Segments()
    let recorder = MeetingRecorder(
      configuration: .init(
        meetingID: UUID(), folder: folder, captureCallSound: false, microphoneUID: uid,
        inputChannelByDeviceUID: [:]),
      onSegment: { track, info in segments.list.withLock { $0.append((track, info)) } },
      onFailure: { _, _ in })
    _ = try await recorder.start()
    #expect(recorder.boundMicrophoneUID == uid)
    // test-fixture-timer: a live observation window, not a completion signal.
    try await Task.sleep(for: .seconds(1))
    let report = await recorder.stop()
    #expect(report.microphone == .finalized)
    let file = try #require(segments.of(.microphone).first)
    let decoded = try MeetingAudioFixture.decode(folder.appendingPathComponent(file.fileName))
    #expect(decoded.count > 8_000)
    #expect(decoded.contains { abs($0) > 0.000_001 }, "the built-in microphone gave only zero")
  }

  // MARK: - Microphone silence hold (#4248)
  #if DEBUG  // the writer's DEBUG-only queue seams

  /// Waits for every block the microphone writer has queued (the hold's releases included).
  private func writerSettled(_ r: Rig) async {
    await r.recorder.microphoneWriterForTesting?.queueBarrierForTesting()
  }

  /// Moves the rig's clock past the hold and runs the hold's due releases.
  private func releaseHeld(_ r: Rig) async {
    await writerSettled(r)
    r.clock.advance(seconds: MeetingRecorder.silenceHoldSeconds + 0.5)
    r.releases.fire(upTo: r.clock.now.withLock { $0 })
    await writerSettled(r)
  }

  @Test("live words get the microphone only when the hold releases it, as the file does")
  func microphoneReachesObserverOnRelease() async throws {
    let r = try rig(callSound: false)
    let observed = Observed()
    r.recorder.liveSamples = observed.observer
    _ = try await r.recorder.start()
    let spoken = Self.micPattern(16_000)
    speak(r.microphones[0], r.clock, spoken)
    await writerSettled(r)
    #expect(observed.of(.microphone).isEmpty, "still held: nothing delivered yet")
    #expect(r.recorder.microphoneReleased == nil)
    await releaseHeld(r)
    #expect(observed.of(.microphone) == spoken, "released: delivered from the writer, in order")
    #expect(r.recorder.microphoneReleased != nil)
    await r.recorder.stop()
    #expect(Self.same(try saved(r, .microphone), spoken))
  }

  #endif

  @Test("Stop delivers the held microphone tail to live words before deliveries end")
  func stopDeliversHeldTail() async throws {
    let r = try rig(callSound: false)
    let observed = Observed()
    r.recorder.liveSamples = observed.observer
    _ = try await r.recorder.start()
    let spoken = Self.micPattern(24_000)
    speak(r.microphones[0], r.clock, spoken)
    await r.recorder.stop()
    #expect(observed.of(.microphone) == spoken, "the whole held tail, once, in order")
    #expect(observed.infos(of: .microphone).first?.acquired.hostTicks == r.recorder.anchor)
    r.recorder.liveSamples = observed.observer
    #expect(r.recorder.liveSamples == nil, "deliveries ended for good after the files closed")
  }

  @Test("silence decided on the writer reaches the file and live words; a clock set before start applies")
  func silenceIntervalsApply() async throws {
    let r = try rig(callSound: false)
    let observed = Observed()
    r.recorder.liveSamples = observed.observer
    let anchor = r.recorder.anchor
    let quarter = AudioConvertNanosToHostTime(250_000_000)
    let at = { MeetingAcquisitionTime(recording: r.meetingID, hostTicks: $0, provenance: .estimated) }
    let muted = [MeetingSilenceInterval(start: at(anchor &+ quarter), end: at(anchor &+ 2 * quarter))]
    r.recorder.setSilenceClock { _, _ in muted }
    _ = try await r.recorder.start()
    let spoken = Self.micPattern(16_000)
    speak(r.microphones[0], r.clock, spoken)
    await r.recorder.stop()
    var expected = spoken
    for i in 4_000..<8_000 { expected[i] = 0 }
    #expect(observed.of(.microphone) == expected)
    #expect(Self.same(try saved(r, .microphone), expected))
    #expect(r.recorder.microphoneHealth?.silencedFrames == 4_000)
  }

  @Test("the microphone meter reads 0 while muted, whatever the device reports")
  func meterZeroWhileMuted() async throws {
    let r = try rig(callSound: false)
    _ = try await r.recorder.start()
    speak(r.microphones[0], r.clock, Self.micPattern(1_600))
    #expect(r.recorder.microphoneLevel == 0.2)
    r.recorder.setMicrophoneMuted(true)
    #expect(r.recorder.microphoneLevel == 0)
    speak(r.microphones[0], r.clock, Self.micPattern(1_600))
    #expect(r.recorder.microphoneLevel == 0, "a new buffer does not overwrite the muted state")
    r.recorder.setMicrophoneMuted(false)
    #expect(r.recorder.microphoneLevel == 0.2)
    await r.recorder.stop()
  }

  /// A buffer the capture thread already admitted is never lost to a Stop racing it: every
  /// offered sample is either recorded or counted as not admitted.
  @Test("Stop racing the capture thread loses no admitted microphone sample")
  func stopRacingCaptureLosesNothing() async throws {
    let r = try rig(callSound: false)
    _ = try await r.recorder.start()
    let deliver = try #require(r.microphones[0].onSamples)
    let offered = OSAllocatedUnfairLock(initialState: 0)
    let running = OSAllocatedUnfairLock(initialState: true)
    let started = BoundedWait.Signal()
    let finished = BoundedWait.Signal()
    let chunk = [Float](repeating: 0.3, count: 160)
    let clock = r.clock
    DispatchQueue.global(qos: .userInteractive).async {
      var sent = 0
      while running.withLock({ $0 }) {
        // Arrival time moves on with the audio, as a real capture thread's does.
        clock.advance(seconds: Double(chunk.count) / 16_000)
        deliver(chunk, 0.2)
        offered.withLock { $0 += chunk.count }
        sent += 1
        if sent == 50 { started.fire() }
      }
      finished.fire()
    }
    try await BoundedWait.until(started)
    await r.recorder.stop()
    running.withLock { $0 = false }
    try await BoundedWait.until(finished)
    let saved = try saved(r, .microphone).count
    let notAdmitted = r.recorder.microphoneSourceHealth.framesNotAdmitted
    #expect(saved + notAdmitted == offered.withLock { $0 })
    #expect(r.recorder.microphoneHealth?.rejectedFrames == 0, "nothing admitted, then refused")
    #expect(saved > 0)
  }
}

/// #4121: when these fail, the meeting's terminal row misreports the call-sound capture's
/// starting device class, rate or rebuild count, or the change rows never reach telemetry.
@Suite("MeetingRecorder call-sound telemetry (#4121)", .tags(.observabilityContract), .serialized)
@MainActor
struct MeetingRecorderCallSoundTelemetryTests {
  private let fixture = MeetingRecorderTests()
  private let started = CallSoundSummary(
    outputTransport: "built_in", configuredRateHz: 48_000, rebuilds: 2, omittedReports: 1)

  @Test("a change row from the call-sound source reaches the recorder's handler unchanged")
  func reportsAreForwarded() async throws {
    let received = OSAllocatedUnfairLock<[CallSoundChangeReport]>(initialState: [])
    let rig = try fixture.rig(onCallSoundReport: { report in received.withLock { $0.append(report) } })
    _ = try await rig.recorder.start()
    let row = CallSoundChangeReport(
      outcome: "start_rebuilt", reason: "nominal_rate", configuredRateHz: 24_000,
      nominalRateHz: 24_000, measuredRateBucket: nil, outputTransport: "bluetooth")
    try #require(rig.calls().first).onReport(row)
    #expect(received.withLock { $0 } == [row])
    await rig.recorder.stop()
  }

  @Test("the live conversion keeps every field and spells reasons and outcomes in the closed vocabulary")
  func liveConversion() {
    guard #available(macOS 14.2, *) else { return }
    #expect(
      MeetingRecorder.changeReport(
        from: .init(
          outcome: .startRebuilt, reason: .nominalRate, configuredRateHz: 24_000,
          nominalRateHz: 16_000, measuredRateBucket: "24000", outputTransport: "usb"))
        == CallSoundChangeReport(
          outcome: "start_rebuilt", reason: "nominal_rate", configuredRateHz: 24_000,
          nominalRateHz: 16_000, measuredRateBucket: "24000", outputTransport: "usb"))
    #expect(
      MeetingRecorder.changeReport(
        from: .init(
          outcome: .stoppedLayout, reason: nil, configuredRateHz: nil, nominalRateHz: nil,
          measuredRateBucket: nil, outputTransport: nil))
        == CallSoundChangeReport(
          outcome: "stopped_layout", reason: nil, configuredRateHz: nil, nominalRateHz: nil,
          measuredRateBucket: nil, outputTransport: nil))
  }

  #if DEBUG
  @Test("the summary is read after the source stops, and a stop or quit that re-enters while the first stop waits on its files keeps it")
  func summaryIsFrozenAtStop() async throws {
    let rig = try fixture.rig()
    _ = try await rig.recorder.start()
    let call = try #require(rig.calls().first)
    call.summary = CallSoundSummary(outputTransport: "built_in", configuredRateHz: 48_000)
    call.summaryAfterStop = started
    let writer = try #require(rig.recorder.microphoneWriterForTesting)
    // The first stop stops the tap, then waits on the held microphone file.
    writer.suspendQueueForTesting()
    let first = Task { @MainActor in await rig.recorder.stop() }
    await MeetingCoordinatorTests.eventually("first stop stopped the tap") { call.stopCount == 1 }
    call.summary = CallSoundSummary(outputTransport: "usb", configuredRateHz: 16_000, rebuilds: 9)
    // A quit re-enters before the first report exists (the held file times out).
    let quit = rig.recorder.stopForQuit(deadline: .now() + 0.2)
    #expect(quit.callSoundSummary == started)
    writer.resumeQueueForTesting()
    #expect(await first.value.callSoundSummary == started)
    #expect(await rig.recorder.stop().callSoundSummary == started)
    #expect(call.stopCount == 1)
  }
  #endif

  @Test("a quit reads the summary after the source stops")
  func quitFreezesSummary() async throws {
    let rig = try fixture.rig()
    _ = try await rig.recorder.start()
    let call = try #require(rig.calls().first)
    call.summaryAfterStop = started
    #expect(rig.recorder.stopForQuit(deadline: .now() + 2).callSoundSummary == started)
  }

  @Test("call sound off, unsupported or failed to start: no summary")
  func noSummaryWithoutARunningSource() async throws {
    for (off, supported, error) in [
      (true, true, nil), (false, false, nil), (false, true, Optional<Error>.some(CancellationError())),
    ] as [(Bool, Bool, Error?)] {
      let rig = try fixture.rig(callSound: !off, callSupported: supported, callStartError: error)
      _ = try await rig.recorder.start()
      #expect(await rig.recorder.stop().callSoundSummary == nil, "off=\(off) supported=\(supported)")
    }
  }

}
