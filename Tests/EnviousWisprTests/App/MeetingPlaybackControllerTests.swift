import AVFoundation
import Foundation
import os
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprAudio
@testable import EnviousWisprCore

/// #3972 C5 (items 29-31): when these fail, meeting playback plays the wrong stretch, plays a
/// gap as noise or skips it, mixes the two tracks out of step, keeps playing a stretch from
/// before a seek or a pause, never finishes, or plays on after the audio was deleted. Real
/// segment files, a fake output: nothing reaches a speaker.
@MainActor
@Suite("Meeting playback", .tags(.productOutcome), .timeLimit(.minutes(1)))
struct MeetingPlaybackControllerTests {
  /// Records what the controller queues and plays a window only when the test says so.
  @MainActor
  @Observable
  final class FakeOutput: MeetingPlaybackOutput {
    private(set) var windows: [[Float]] = []
    @ObservationIgnored private var pending: [@MainActor () -> Void] = []
    /// Completions of windows dropped by `stop()`, which a real player may still deliver.
    @ObservationIgnored private var stale: [@MainActor () -> Void] = []
    private(set) var starts = 0
    private(set) var activates = 0
    private(set) var flushes = 0
    private(set) var suspends = 0
    private(set) var stops = 0
    var failStart = false
    var failActivate = false
    var failFlush = false
    /// Runs inside every stop, so a test can look at the files at the moment playback stops.
    @ObservationIgnored var onStop: (() -> Void)?

    struct StartFailed: Error {}

    func start(_ ready: @escaping @MainActor (Bool) -> Void) {
      if failStart {
        ready(false)
        return
      }
      starts += 1
      ready(true)
    }

    func activate(_ ready: @escaping @MainActor (Bool) -> Void) {
      if failActivate {
        ready(false)
        return
      }
      activates += 1
      ready(true)
    }

    func flush(_ resumed: @escaping @MainActor (Bool) -> Void) {
      flushes += 1
      stale += pending
      pending = []
      resumed(!failFlush)
    }

    func suspend() {
      suspends += 1
      stale += pending
      pending = []
    }

    private(set) var rates: [Float] = []
    func setRate(_ rate: Float) { rates.append(rate) }

    func enqueue(_ samples: [Float], played: @escaping @MainActor () -> Void) {
      windows.append(samples)
      pending.append(played)
    }

    func stop(_ silenced: @escaping @MainActor () -> Void) {
      onStop?()
      stops += 1
      stale += pending
      pending = []
      silenced()
    }

    /// The oldest queued window finishes playing.
    func playNext() {
      guard !pending.isEmpty else { return }
      pending.removeFirst()()
    }

    /// Delivers the completions of windows a stop dropped.
    func playStale() {
      let calls = stale
      stale = []
      calls.forEach { $0() }
    }
  }

  static let rate = 16
  static func value(_ i: Int, seed: Int) -> Float { MeetingAudioFixture.value(i, seed: seed) }

  func eventually(_ label: String, _ condition: @escaping @MainActor () -> Bool) async {
    await MeetingCoordinatorTests.eventually(label, condition)
  }

  @Test("plays a track's audio window by window, in order, and finishes at its end")
  func playsInOrder() async throws {
    let folder = try MeetingAudioFixture.folder("playback")
    let mic = try MeetingAudioFixture.writeSegment(in: folder, index: 1, startMs: 0, frames: 24_000)
    let output = FakeOutput()
    let player = MeetingPlaybackController(
      files: [.microphone: [(mic, 0)]], durationMs: 1_500, output: output, windowMs: 250)
    player.play()
    #expect(player.state == .playing)
    await eventually("four queued") { output.windows.count == 4 }
    // The first window is the file's first 250 ms, sample for sample.
    #expect(output.windows[0].count == 250 * Self.rate)
    #expect(abs(output.windows[0][100] - Self.value(100, seed: 0)) <= MeetingAudioFixture.tolerance)
    #expect(abs(output.windows[1][0] - Self.value(4_000, seed: 0)) <= MeetingAudioFixture.tolerance)
    output.playNext()
    #expect(player.positionMs == 250)
    await eventually("fifth queued") { output.windows.count == 5 }
    output.playNext()
    #expect(player.positionMs == 500)
    await eventually("sixth queued") { output.windows.count == 6 }
    for _ in 0..<4 { output.playNext() }
    #expect(player.positionMs == 1_500)
    #expect(player.state == .finished)
    #expect(output.windows.count == 6, "never more than the meeting")
    // Play after the end starts again from the beginning.
    player.play()
    #expect(player.positionMs == 0)
    #expect(player.state == .playing)
    player.stop()
  }

  @Test("both tracks are mixed on one timeline; a gap plays as silence")
  func twoTracksAndGaps() async throws {
    let folder = try MeetingAudioFixture.folder("playback-mix")
    let mic = try MeetingAudioFixture.writeSegment(in: folder, index: 1, startMs: 0, frames: 8_000)
    let call = try MeetingAudioFixture.writeSegment(
      in: folder, track: .callSound, index: 1, startMs: 0, frames: 16_000, seed: 1)
    let output = FakeOutput()
    let player = MeetingPlaybackController(
      files: [.microphone: [(mic, 0)], .callSound: [(call, 0)]], durationMs: 1_500,
      output: output, windowMs: 500)
    player.play()
    await eventually("all three queued") { output.windows.count == 3 }
    let i = 1_234
    #expect(
      abs(output.windows[0][i] - (Self.value(i, seed: 0) + Self.value(i, seed: 1)))
        <= 2 * MeetingAudioFixture.tolerance)
    // 500..1000 ms: the microphone file ended, the call sound goes on.
    #expect(
      abs(output.windows[1][10] - Self.value(8_010, seed: 1)) <= MeetingAudioFixture.tolerance)
    // 1000..1500 ms: no file covers it on either track.
    #expect(output.windows[2].allSatisfy { $0 == 0 })
    player.stop()
  }

  /// A 16 kHz mono 16-bit segment holding one constant level, for clipping.
  private static func writeLevel(
    _ level: Float, in folder: URL, track: MeetingTrackKind, frames: Int
  ) throws -> URL {
    let url = folder.appendingPathComponent(
      MeetingSegmentNaming.fileName(
        track: track, variant: .raw, index: 1, startMs: 0, partial: false))
    let file = try AVAudioFile(
      forWriting: url,
      settings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000.0, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
      ],
      commonFormat: .pcmFormatFloat32, interleaved: false)
    let buffer = try #require(
      AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames)))
    buffer.frameLength = AVAudioFrameCount(frames)
    for i in 0..<frames { buffer.floatChannelData![0][i] = level }
    try file.write(from: buffer)
    return url
  }

  @Test("Save audio's sample mix equals playback's and the values the files hold (#4799)")
  func sampleMixMatchesPlaybackAndFiles() throws {
    let folder = try MeetingAudioFixture.folder("sample-mix")
    let mic = try MeetingAudioFixture.writeSegment(in: folder, index: 1, startMs: 0, frames: 8_000)
    let call = try MeetingAudioFixture.writeSegment(
      in: folder, track: .callSound, index: 1, startMs: 0, frames: 16_000, seed: 1)
    let tracks = try MeetingPlaybackController.load([
      .microphone: [.init(url: mic, startMs: 0, logicalFrames: nil)],
      .callSound: [.init(url: call, startMs: 0, logicalFrames: nil)],
    ])

    // An offset that falls between milliseconds, across the end of the microphone file.
    let start = 7_990
    let mixed = try MeetingPlaybackController.mixSamples(tracks, start: start, count: 20)
    for k in 0..<20 {
      let i = start + k
      let expected = (i < 8_000 ? Self.value(i, seed: 0) : 0) + Self.value(i, seed: 1)
      #expect(abs(mixed[k] - expected) <= 2 * MeetingAudioFixture.tolerance)
    }
    // Playback's millisecond view reads the same samples.
    #expect(
      try MeetingPlaybackController.mix(tracks, startMs: 100, count: 2)
        == MeetingPlaybackController.mixSamples(tracks, start: 1_600, count: 32))
    // Past both files: silence.
    #expect(
      try MeetingPlaybackController.mixSamples(tracks, start: 16_000, count: 64)
        .allSatisfy { $0 == 0 })
  }

  @Test("two loud tracks are clipped to the sample range in the sample mix (#4799)")
  func sampleMixClips() throws {
    let folder = try MeetingAudioFixture.folder("sample-mix-clip")
    let mic = try Self.writeLevel(0.75, in: folder, track: .microphone, frames: 4_000)
    let call = try Self.writeLevel(0.75, in: folder, track: .callSound, frames: 4_000)
    let tracks = try MeetingPlaybackController.load([
      .microphone: [.init(url: mic, startMs: 0, logicalFrames: nil)],
      .callSound: [.init(url: call, startMs: 0, logicalFrames: nil)],
    ])

    // 0.75 + 0.75 = 1.5, clipped to 1, through both entry points at a millisecond boundary.
    #expect(
      try MeetingPlaybackController.mixSamples(tracks, start: 1_600, count: 96)
        == [Float](repeating: 1, count: 96))
    #expect(
      try MeetingPlaybackController.mix(tracks, startMs: 100, count: 6)
        == [Float](repeating: 1, count: 96))
  }

  @Test("a seek or a pause fences every window and completion from before it")
  func seekAndPauseFence() async throws {
    let folder = try MeetingAudioFixture.folder("playback-seek")
    let mic = try MeetingAudioFixture.writeSegment(in: folder, index: 1, startMs: 0, frames: 32_000)
    let output = FakeOutput()
    let player = MeetingPlaybackController(
      files: [.microphone: [(mic, 0)]], durationMs: 2_000, output: output, windowMs: 250)
    player.play()
    await eventually("four queued") { output.windows.count == 4 }
    player.seek(toMs: 1_500)
    #expect(player.positionMs == 1_500)
    output.playStale()
    #expect(player.positionMs == 1_500, "a window from before the seek moves nothing")
    await eventually("queued after seek") { output.windows.count == 6 }
    #expect(
      abs(output.windows[4][0] - Self.value(24_000, seed: 0)) <= MeetingAudioFixture.tolerance)

    player.pause()
    #expect(player.state == .paused)
    output.playStale()
    #expect(player.positionMs == 1_500)
    // Scrubbing while paused moves the position and stays paused.
    player.seek(toMs: 250)
    #expect(player.state == .paused)
    #expect(player.positionMs == 250)
    player.play()
    await eventually("resumed") { output.windows.count == 10 }
    #expect(abs(output.windows[6][0] - Self.value(4_000, seed: 0)) <= MeetingAudioFixture.tolerance)
    // Seeks are clamped to the meeting; a seek to the end while playing finishes.
    player.seek(toMs: 99_999)
    #expect(player.positionMs == 2_000)
    #expect(player.state == .finished)
    player.seek(toMs: -5)
    #expect(player.positionMs == 0)
    #expect(player.state == .paused)
    // A seek while playing flushes queued buffers in-place without reopening the engine.
    let startsBefore = output.starts
    let flushesBefore = output.flushes
    player.play()
    player.seek(toMs: 500)
    #expect(output.starts == startsBefore + 1)
    #expect(output.flushes == flushesBefore + 1)
    player.stop()
  }

  /// Holds each window read until the test releases it, so the test decides which lands first.
  @MainActor
  @Observable
  final class ReadGates {
    private(set) var parked: Set<Int> = []
    /// Reads that entered and have not finished; 0 after `shutdown` once every read is done.
    private(set) var inFlight = 0
    @ObservationIgnored private var waiting: [Int: CheckedContinuation<Void, Never>] = [:]
    @ObservationIgnored private var closed = false

    func wait(_ startMs: Int) async {
      guard !closed else { return }
      await withCheckedContinuation { continuation in
        waiting[startMs] = continuation
        parked.insert(startMs)
      }
    }

    func release(_ startMs: Int) {
      parked.remove(startMs)
      waiting.removeValue(forKey: startMs)?.resume()
    }

    /// Releases every parked read and lets later ones through, so no read outlives the test.
    func shutdown() {
      closed = true
      for startMs in Array(waiting.keys) { release(startMs) }
    }

    /// The real window reader behind this gate, counted in `inFlight`.
    func reader() -> MeetingPlaybackController.Reader {
      { files, loaded, startMs, count in
        await self.enter()
        await self.wait(startMs)
        do {
          let result = try await MeetingPlaybackController.readWindow(files, loaded, startMs, count)
          await self.leave()
          return result
        } catch {
          await self.leave()
          throw error
        }
      }
    }

    private func enter() { inFlight += 1 }
    private func leave() { inFlight -= 1 }
  }

  /// Ends a gated test: stops the player, lets every parked read finish, and waits until none
  /// is left running.
  func finish(_ player: MeetingPlaybackController, _ gates: ReadGates) async {
    player.stop()
    gates.shutdown()
    await eventually("every read finished") { gates.inFlight == 0 }
  }

  @Test("a window read that lands after a seek is dropped and the new place is read next")
  func lateReadAfterSeek() async throws {
    let folder = try MeetingAudioFixture.folder("playback-late")
    let mic = try MeetingAudioFixture.writeSegment(in: folder, index: 1, startMs: 0, frames: 32_000)
    let output = FakeOutput()
    let gates = ReadGates()
    let player = MeetingPlaybackController(
      files: [.microphone: [(mic, 0)]], durationMs: 2_000, output: output, windowMs: 250,
      read: gates.reader())
    player.play()
    player.seek(toMs: 1_500)
    // One read at a time: the read from before the seek is still the only one running.
    await eventually("old read parked") { gates.parked == [0] }
    gates.release(0)
    // It lands after the seek: dropped, nothing queued, and the new place is read next.
    await eventually("stale read dropped") { player.staleReadsDropped == 1 && gates.parked == [1_500] }
    #expect(output.windows.isEmpty)
    gates.release(1_500)
    await eventually("new window queued") {
      output.windows.count == 1 && gates.parked.contains(1_750)
    }
    #expect(abs(output.windows[0][0] - Self.value(24_000, seed: 0)) <= MeetingAudioFixture.tolerance)
    gates.release(1_750)
    await eventually("second window queued") { output.windows.count == 2 }
    #expect(abs(output.windows[1][0] - Self.value(28_000, seed: 0)) <= MeetingAudioFixture.tolerance)
    output.playNext()
    output.playNext()
    #expect(player.state == .finished)
    #expect(player.positionMs == 2_000)
    #expect(output.windows.count == 2)
    await finish(player, gates)
  }

  @Test("no readable audio is unavailable; one damaged file plays as silence")
  func missingAndDamagedFiles() async throws {
    let folder = try MeetingAudioFixture.folder("playback-missing")
    let gone = folder.appendingPathComponent("mic-00001-s000000000.caf")
    let none = FakeOutput()
    let empty = MeetingPlaybackController(
      files: [.microphone: [(gone, 0)]], durationMs: 1_000, output: none, windowMs: 250)
    empty.play()
    await eventually("unavailable") { empty.state == .unavailable }
    #expect(none.windows.isEmpty)
    empty.play()
    #expect(empty.state == .unavailable, "it never tries again")

    let good = try MeetingAudioFixture.writeSegment(
      in: folder, index: 2, startMs: 500, frames: 8_000)
    let damaged = folder.appendingPathComponent("mic-00003-s000001000.caf")
    try Data(repeating: 7, count: 512).write(to: damaged)
    let output = FakeOutput()
    let player = MeetingPlaybackController(
      files: [.microphone: [(gone, 0), (good, 500), (damaged, 1_000)]], durationMs: 1_500,
      output: output, windowMs: 500)
    player.play()
    await eventually("all three queued") { output.windows.count == 3 }
    #expect(player.state == .playing)
    #expect(output.windows[0].allSatisfy { $0 == 0 }, "the missing first file is silence")
    #expect(abs(output.windows[1][0] - Self.value(0, seed: 0)) <= MeetingAudioFixture.tolerance)
    player.stop()
  }

  @Test("audio deleted while playing: the next window fails and playback stops")
  func deletedWhilePlaying() async throws {
    let folder = try MeetingAudioFixture.folder("playback-delete")
    let first = try MeetingAudioFixture.writeSegment(
      in: folder, index: 1, startMs: 0, frames: 32_000)
    let second = try MeetingAudioFixture.writeSegment(
      in: folder, index: 2, startMs: 2_000, frames: 16_000)
    let output = FakeOutput()
    let player = MeetingPlaybackController(
      files: [.microphone: [(first, 0), (second, 2_000)]], durationMs: 3_000, output: output,
      windowMs: 500)
    player.play()
    await eventually("four queued") { output.windows.count == 4 }
    try FileManager.default.removeItem(at: second)
    output.playNext()
    await eventually("unavailable") { player.state == .unavailable }
    #expect(output.stops >= 1)
    #expect(output.windows.count == 4)
  }

  @Test("an output that cannot start leaves playback unavailable; an empty meeting plays nothing")
  func outputStartFails() {
    let output = FakeOutput()
    output.failStart = true
    let player = MeetingPlaybackController(
      files: [:], durationMs: 1_000, output: output, windowMs: 250)
    player.play()
    #expect(player.state == .unavailable)
    let silent = MeetingPlaybackController(
      files: [:], durationMs: 0, output: FakeOutput(), windowMs: 250)
    silent.play()
    #expect(silent.state == .idle)
  }

  @Test("a record's files come from its own segment list and folder")
  func filesFromRecord() {
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    record.segments = [
      .microphone: [
        MeetingSegmentInfo(
          index: 1, fileName: "mic-00001-s000000000.caf", startMs: 0, frameCount: 16_000)
      ]
    ]
    let source = MeetingPlaybackSource(record: record, folder: URL(fileURLWithPath: "/tmp/meeting"))
    #expect(source.files[.microphone]?.first?.url.lastPathComponent == "mic-00001-s000000000.caf")
    #expect(source.files[.microphone]?.first?.startMs == 0)
    #expect(source.files[.callSound] == nil)
    #expect(source.durationMs == record.recordedDurationMs)
  }

  @Test("the detail keeps its player for the same source, replaces it for a new one, drops it for none")
  func sourceChanges() {
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    let folder = URL(fileURLWithPath: "/tmp/meeting")
    record.segments = [
      .microphone: [MeetingSegmentInfo(index: 1, fileName: "a.caf", startMs: 0, frameCount: 16_000)]
    ]
    let first = MeetingPlaybackSource(record: record, folder: folder)
    // A recovery that found one more file changes the inventory and the length.
    record.segments[.microphone]?.append(
      MeetingSegmentInfo(index: 2, fileName: "b.caf", startMs: 1_000, frameCount: 16_000))
    let recovered = MeetingPlaybackSource(record: record, folder: folder)
    #expect(MeetingPlaybackSource.change(from: first, to: first) == .keep)
    #expect(MeetingPlaybackSource.change(from: first, to: recovered) == .replace)
    #expect(MeetingPlaybackSource.change(from: nil, to: first) == .replace)
    #expect(MeetingPlaybackSource.change(from: first, to: nil) == .drop)
    #expect(recovered.durationMs > first.durationMs)
  }

  /// When this fails, a note typed after the meeting shows a fake 0:00, or ignores where the
  /// user moved the play bar.
  @Test("a player never played or moved has no position; a seek gives it the seek place")
  func positionIsKnownOnlyAfterPlayOrSeek() throws {
    let folder = try MeetingAudioFixture.folder("playback-known")
    let mic = try MeetingAudioFixture.writeSegment(in: folder, index: 1, startMs: 0, frames: 16_000)
    let player = MeetingPlaybackController(
      files: [.microphone: [(mic, 0)]], durationMs: 1_000, output: FakeOutput(), windowMs: 250)
    #expect(!player.hasPosition)
    player.seek(toMs: 600)
    #expect(player.hasPosition && player.positionMs == 600 && player.state == .idle)
  }

  @Test("a seek to the end finishes in every state; the next Play starts over")
  func seekToEndFromEveryState() async throws {
    let folder = try MeetingAudioFixture.folder("playback-end")
    let mic = try MeetingAudioFixture.writeSegment(in: folder, index: 1, startMs: 0, frames: 16_000)
    for pauseFirst in [false, true] {
      let output = FakeOutput()
      let player = MeetingPlaybackController(
        files: [.microphone: [(mic, 0)]], durationMs: 1_000, output: output, windowMs: 250)
      if pauseFirst {
        player.play()
        await eventually("queued") { output.windows.count == 4 }
        player.pause()
      }
      player.seek(toMs: 1_000)
      #expect(player.state == .finished, "paused first: \(pauseFirst)")
      player.play()
      #expect(player.state == .playing)
      #expect(player.positionMs == 0)
      await eventually("plays from the start") { output.windows.count >= (pauseFirst ? 8 : 4) }
      #expect(
        abs(output.windows[pauseFirst ? 4 : 0][0] - Self.value(0, seed: 0))
          <= MeetingAudioFixture.tolerance)
      player.stop()
    }
  }

  @Test("many quick seeks keep one read in flight and play the last place")
  func seeksCoalesce() async throws {
    let folder = try MeetingAudioFixture.folder("playback-coalesce")
    let mic = try MeetingAudioFixture.writeSegment(in: folder, index: 1, startMs: 0, frames: 48_000)
    let output = FakeOutput()
    let gates = ReadGates()
    let player = MeetingPlaybackController(
      files: [.microphone: [(mic, 0)]], durationMs: 3_000, output: output, windowMs: 250,
      read: gates.reader())
    player.play()
    await eventually("first read parked") { gates.parked == [0] }
    for target in stride(from: 100, through: 2_500, by: 100) { player.seek(toMs: target) }
    #expect(gates.parked == [0], "no new read while one is still running")
    gates.release(0)
    await eventually("the latest place is read next") { gates.parked == [2_500] }
    #expect(player.staleReadsDropped == 1)
    gates.release(2_500)
    await eventually("queued") { output.windows.count == 1 }
    #expect(abs(output.windows[0][0] - Self.value(40_000, seed: 0)) <= MeetingAudioFixture.tolerance)
    // The next window's read is under way before the drain, so the drain covers it.
    await eventually("trailing read parked") { gates.parked == [2_750] && gates.inFlight == 1 }
    await finish(player, gates)
  }

  private nonisolated final class TestGraph: MeetingPlaybackGraph, @unchecked Sendable {
    var onActivate: (() throws -> Void)?
    var onSilence: (() -> Void)?
    var onClose: (() -> Void)?
    private(set) var activateCalls = 0
    private(set) var transportCalls: [Bool] = []
    private(set) var silencedCount = 0
    private(set) var closedCount = 0

    func setRate(_ rate: Float) {}
    func enqueue(_ samples: [Float], played: @escaping @MainActor () -> Void) {}

    func activate() throws {
      activateCalls += 1
      try onActivate?()
    }

    func transport(playing: Bool) throws {
      transportCalls.append(playing)
    }

    func silence() {
      silencedCount += 1
      onSilence?()
    }

    func tearDown() {
      closedCount += 1
      onClose?()
    }
  }

  nonisolated final class SignalLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private var continuation: CheckedContinuation<Bool, Never>?

    func fire() {
      let cont = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
        guard !signaled else { return nil }
        signaled = true
        defer { continuation = nil }
        return continuation
      }
      cont?.resume(returning: true)
    }

    func wait(
      _ label: String,
      timeout: Duration = .seconds(10),
      sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
      let arrived = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
        let alreadySignaled = lock.withLock { () -> Bool in
          if signaled { return true }
          continuation = cont
          return false
        }
        if alreadySignaled {
          cont.resume(returning: true)
          return
        }
        Task { @MainActor in
          // deadline-fallback: bounded hang guard only; assertions follow latch signal.
          try? await Task.sleep(for: timeout)
          let expired = self.lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            guard let pending = self.continuation else { return nil }
            self.continuation = nil
            return pending
          }
          expired?.resume(returning: false)
        }
      }
      try #require(arrived, "signal timed out: \(label)", sourceLocation: sourceLocation)
    }
  }

  @Test("cold Play keeps main actor responsive while output open is held (#4891)")
  func playKeepsMainActorResponsiveWhileOutputOpenIsHeld() async throws {
    let device = MeetingPlaybackDevice()
    let openEntered = SignalLatch()
    let releaseOpen = DispatchSemaphore(value: 0)
    defer { releaseOpen.signal() }
    let output = MeetingPlaybackEngineOutput(device: device) {
      openEntered.fire()
      releaseOpen.wait()
      return TestGraph()
    }
    let player = MeetingPlaybackController(
      media: .transcript(DictationPlaybackTests.SilentAudio()), durationMs: 1_000, output: output)

    player.play()
    #expect(player.state == .starting)
    try await openEntered.wait("makeGraph entered")

    // Main actor remains responsive while makeGraph() is blocked off-main.
    var mainCallbackRan = false
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async {
        mainCallbackRan = true
        continuation.resume()
      }
    }
    #expect(mainCallbackRan)
    #expect(player.state == .starting)

    releaseOpen.signal()
    await eventually("starts playing after open unblocks") { player.state == .playing }
    player.stop()
  }

  @Test("cancelling starting replacement leaves incumbent controls, pause, and EOF replay usable (#4891)")
  func cancellingStartingReplacementPreservesIncumbentControlsAndReplay() async throws {
    let arbiter = PlaybackArbiter()
    let folder = try MeetingAudioFixture.folder("playback-cancel-incumbent")
    let mic = try MeetingAudioFixture.writeSegment(in: folder, index: 1, startMs: 0, frames: 32_000)

    let outputA = FakeOutput()
    let playerA = MeetingPlaybackController(
      media: .meeting([
        .microphone: [MeetingTrackAudio.SourceFile(url: mic, startMs: 0, logicalFrames: nil)]
      ]), durationMs: 2_000, output: outputA, windowMs: 1_000,
      sourceID: .dictation(UUID()), arbiter: arbiter)
    playerA.play()
    await eventually("A queues two windows") { outputA.windows.count == 2 }
    outputA.playNext()
    outputA.playNext()
    #expect(playerA.state == .finished)

    // Replay from EOF, then pause.
    playerA.play()
    #expect(playerA.state == .playing)
    #expect(playerA.positionMs == 0)
    playerA.pause()
    #expect(playerA.state == .paused)

    // Start B whose open blocks on a semaphore. While B is .starting, A stays paused and usable.
    let device = MeetingPlaybackDevice()
    let bOpenEntered = SignalLatch()
    let releaseBOpen = DispatchSemaphore(value: 0)
    defer { releaseBOpen.signal() }
    let bGraph = TestGraph()
    let bClosed = SignalLatch()
    bGraph.onClose = { bClosed.fire() }
    let outputB = MeetingPlaybackEngineOutput(device: device) {
      bOpenEntered.fire()
      releaseBOpen.wait()
      return bGraph
    }
    let playerB = MeetingPlaybackController(
      media: .transcript(DictationPlaybackTests.SilentAudio()), durationMs: 1_000, output: outputB,
      sourceID: .dictation(UUID()), arbiter: arbiter)
    playerB.play()
    #expect(playerB.state == .starting)
    try await bOpenEntered.wait("B makeGraph entered")

    // User cancels B (pause) before B's open returns; A stays usable from Pause & active Play.
    playerB.pause()
    #expect(playerB.state == .paused)
    playerA.play()
    #expect(playerA.state == .playing)

    // Start B again while A IS actively playing, then cancel B with pause(): A stays playing and responsive.
    let b2OpenEntered = SignalLatch()
    let releaseB2Open = DispatchSemaphore(value: 0)
    defer { releaseB2Open.signal() }
    let b2Graph = TestGraph()
    let b2Closed = SignalLatch()
    b2Graph.onClose = { b2Closed.fire() }
    let deviceB2 = MeetingPlaybackDevice()
    let heldPlayerB2 = MeetingPlaybackController(
      media: .transcript(DictationPlaybackTests.SilentAudio()), durationMs: 1_000,
      output: MeetingPlaybackEngineOutput(device: deviceB2) {
        b2OpenEntered.fire()
        releaseB2Open.wait()
        return b2Graph
      },
      sourceID: .dictation(UUID()), arbiter: arbiter)
    heldPlayerB2.play()
    #expect(heldPlayerB2.state == .starting)
    #expect(playerA.state == .playing)
    try await b2OpenEntered.wait("B2 makeGraph entered")
    heldPlayerB2.pause()
    #expect(heldPlayerB2.state == .paused)
    #expect(playerA.state == .playing)

    releaseBOpen.signal()
    releaseB2Open.signal()
    try await bClosed.wait("B closed")
    try await b2Closed.wait("B2 closed")
    #expect(bGraph.closedCount == 1)
    #expect(b2Graph.closedCount == 1)
    #expect(playerA.state == .playing)
    #expect(playerB.state == .paused)
    playerA.seek(toMs: 500)
    #expect(playerA.positionMs == 500)
    playerA.stop()
    playerB.stop()
  }

  @Test("dropping incumbent controller waits for implicit driver silence before replacement starts (#4891)")
  func controllerDeinitHandoffWaitsForImplicitSilenceBeforeReplacementStarts() async throws {
    let arbiter = PlaybackArbiter()
    let device = MeetingPlaybackDevice()
    let silenceEntered = SignalLatch()
    let releaseSilence = DispatchSemaphore(value: 0)
    defer { releaseSilence.signal() }
    let graphA = TestGraph()
    graphA.onSilence = {
      silenceEntered.fire()
      releaseSilence.wait()
    }
    let graphB = TestGraph()

    do {
      let outputA = MeetingPlaybackEngineOutput(device: device) { graphA }
      let playerA = MeetingPlaybackController(
        media: .transcript(DictationPlaybackTests.SilentAudio()), durationMs: 2_000, output: outputA,
        sourceID: .dictation(UUID()), arbiter: arbiter)
      playerA.play()
      await eventually("A reaches playing") { playerA.state == .playing }
      // Drop playerA (and outputA) via ARC deinit while audio output hasn't finished silencing.
    }

    let outputB = MeetingPlaybackEngineOutput(device: device) { graphB }
    let playerB = MeetingPlaybackController(
      media: .transcript(DictationPlaybackTests.SilentAudio()), durationMs: 2_000, output: outputB,
      sourceID: .dictation(UUID()), arbiter: arbiter)
    playerB.play()

    try await silenceEntered.wait("A implicit silence entered")
    // Give main queue turns while A's implicit silence is blocked: B must stay waiting before activate.
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
    #expect(graphB.activateCalls == 0)
    #expect(playerB.state == .starting)

    releaseSilence.signal()
    await eventually("B activates and plays once A's implicit silence finishes") {
      playerB.state == .playing
    }
    #expect(graphB.activateCalls == 1)
    playerB.stop()
  }

  @Test("dropping a queued output before its slot opens acknowledges silence immediately (#4891)")
  func queuedOutputDeinitAcknowledgesImplicitSilence() async throws {
    let arbiter = PlaybackArbiter()
    let device = MeetingPlaybackDevice()
    let holderEntered = SignalLatch()
    let releaseHolder = DispatchSemaphore(value: 0)
    defer { releaseHolder.signal() }

    let holder = MeetingPlaybackController(
      media: .transcript(DictationPlaybackTests.SilentAudio()), durationMs: 1_000,
      output: MeetingPlaybackEngineOutput(device: device) {
        holderEntered.fire()
        releaseHolder.wait()
        return TestGraph()
      },
      sourceID: .dictation(UUID()), arbiter: arbiter)
    holder.play()
    try await holderEntered.wait("holder acquired preparing slot")

    let queuedID = PlaybackSourceID.dictation(UUID())
    do {
      let queued = MeetingPlaybackController(
        media: .transcript(DictationPlaybackTests.SilentAudio()), durationMs: 1_000,
        output: MeetingPlaybackEngineOutput(device: device) { TestGraph() },
        sourceID: queuedID, arbiter: arbiter)
      queued.play()
      #expect(queued.state == .starting)
      // Drop queued while waiting in MeetingPlaybackDevice with no session allocated yet.
    }

    #expect(!arbiter.isSilencing(queuedID))
    releaseHolder.signal()
    holder.stop()
  }

  @Test("replacement verifies output at activation and reports activation failure visibly (#4891)")
  func replacementActivatesAndReportsActivationFailureVisibly() async throws {
    struct ActivationError: Error {}
    let arbiter = PlaybackArbiter()
    let device = MeetingPlaybackDevice()

    let incumbent = MeetingPlaybackController(
      media: .transcript(DictationPlaybackTests.SilentAudio()), durationMs: 2_000,
      output: FakeOutput(), sourceID: .dictation(UUID()), arbiter: arbiter)
    incumbent.play()
    #expect(incumbent.state == .playing)

    let goodGraph = TestGraph()
    let goodReplacement = MeetingPlaybackController(
      media: .transcript(DictationPlaybackTests.SilentAudio()), durationMs: 2_000,
      output: MeetingPlaybackEngineOutput(device: device) { goodGraph },
      sourceID: .dictation(UUID()), arbiter: arbiter)
    goodReplacement.play()
    await eventually("good replacement activates and plays") {
      goodReplacement.state == .playing
    }
    #expect(goodGraph.activateCalls == 1)

    let badGraph = TestGraph()
    let badClosed = SignalLatch()
    badGraph.onClose = { badClosed.fire() }
    badGraph.onActivate = { throw ActivationError() }
    let badReplacement = MeetingPlaybackController(
      media: .transcript(DictationPlaybackTests.SilentAudio()), durationMs: 2_000,
      output: MeetingPlaybackEngineOutput(device: device) { badGraph },
      sourceID: .dictation(UUID()), arbiter: arbiter)
    badReplacement.play()
    await eventually("failed activation reports unavailable cleanly") {
      badReplacement.state == .unavailable
    }
    try await badClosed.wait("badGraph closed after activation failure")
    #expect(badGraph.closedCount == 1)
    goodReplacement.stop()
  }

  /// The windows the player asks its audio for, in milliseconds of the recording.
  private final class WindowLog: PlaybackWindowAudio, Sendable {
    let windows = OSAllocatedUnfairLock(initialState: [Range<Int>]())

    func window(startMs: Int, count: Int) throws -> [Float] {
      windows.withLock { $0.append(startMs..<startMs + count) }
      return [Float](repeating: 0, count: count * 16)
    }
  }

  /// #5613: when this fails, "play only this person" on Transcribe a File lets the next person
  /// be heard, skips words, or never ends.
  @Test("only the wanted stretches are read, each to its exact end, then it ends as a file does")
  func playsOnlyTheWantedStretches() async {
    let log = WindowLog()
    let output = FakeOutput()
    let player = MeetingPlaybackController(
      media: .transcript(log), durationMs: 3_000, output: output, windowMs: 250)
    player.setPlaybackRate(1.5)
    player.play(only: [100..<500, 900..<1_000, 2_900..<3_500])
    let expected = [100..<350, 350..<500, 900..<1_000, 2_900..<3_000]
    // The last stretch is cut at the end of the recording.
    #expect(player.ranges == [100..<500, 900..<1_000, 2_900..<3_000])
    #expect(player.positionMs == 100)
    #expect(player.jump == .init(count: 1, refilled: true))
    // At the end of a stretch the position is already the next one's start, which is a jump.
    for (index, (position, jumps)) in [(350, 1), (900, 2), (2_900, 3), (3_000, 3)].enumerated() {
      await eventually("window \(index)") { output.windows.count == 4 }
      output.playNext()
      #expect(player.positionMs == position)
      #expect(player.jump == .init(count: jumps, refilled: jumps == 1))
    }
    #expect(log.windows.withLock { $0 } == expected)
    #expect(player.state == .finished)
    #expect(player.ranges == nil)
    #expect(player.playbackRate == 1.5)

    // The next Play is the whole recording again.
    player.play()
    #expect(player.positionMs == 0)
    await eventually("the whole recording") { output.windows.count == 8 }
    #expect(
      log.windows.withLock { Array($0.suffix(4)) }
        == [0..<250, 250..<500, 500..<750, 750..<1_000])
    player.stop()
  }

  /// #5634: when this fails, a video's picture takes a jump for hearing, or hearing for a jump,
  /// and shows another moment than the one that is heard.
  @Test("a seek is a jump, playing or not; a window that was heard is not")
  func jumpsAreCounted() async {
    let output = FakeOutput()
    let player = MeetingPlaybackController(
      media: .transcript(WindowLog()), durationMs: 3_000, output: output, windowMs: 250)
    player.play()
    await eventually("playing") { output.windows.count == 4 }
    output.playNext()
    #expect(player.positionMs == 250)
    #expect(player.jump == .init(count: 0, refilled: false))
    player.seek(toMs: 350)
    #expect(player.jump == .init(count: 1, refilled: true))
    player.pause()
    player.seek(toMs: 350)
    #expect(player.jump == .init(count: 2, refilled: true))

    // The second stretch starts where the first one ends, so nothing is skipped.
    let played = output.windows.count
    player.play(only: [1_000..<1_100, 1_100..<1_200])
    await eventually("both stretches") { output.windows.count == played + 2 }
    output.playNext()
    #expect(player.positionMs == 1_100)
    #expect(player.jump == .init(count: 3, refilled: true))
    player.stop()
  }

  @Test("stretches that end before the recording does still finish; the wait is not read")
  func lastStretchEndsPlayback() async {
    let log = WindowLog()
    let output = FakeOutput()
    let player = MeetingPlaybackController(
      media: .transcript(log), durationMs: 60_000, output: output, windowMs: 250)
    player.play(only: [1_000..<1_100])
    await eventually("the only window") { output.windows.count == 1 }
    output.playNext()
    #expect(player.state == .finished)
    #expect(log.windows.withLock { $0 } == [1_000..<1_100])
    // Nothing to play is nothing done.
    player.play(only: [])
    player.play(only: [70_000..<80_000])
    #expect(player.state == .finished)
  }

  @Test("a seek or a pause by the person ends the stretches", arguments: [true, false])
  func aSeekOrPauseEndsTheStretches(seeks: Bool) async {
    let log = WindowLog()
    let output = FakeOutput()
    let player = MeetingPlaybackController(
      media: .transcript(log), durationMs: 3_000, output: output, windowMs: 250)
    // Started while everything plays: the stretches take over at once.
    player.play()
    await eventually("playing") { output.windows.count == 4 }
    player.play(only: [1_000..<1_100, 2_000..<2_100])
    await eventually("both stretches") { output.windows.count == 6 }
    #expect(
      log.windows.withLock { Array($0.suffix(2)) } == [1_000..<1_100, 2_000..<2_100])
    if seeks {
      player.seek(toMs: 1_050)
    } else {
      player.pause()
      #expect(player.ranges == nil)
      player.seek(toMs: 1_050)
      player.play()
    }
    #expect(player.ranges == nil)
    await eventually("reading on past the stretch") { output.windows.count == 10 }
    #expect(
      log.windows.withLock { Array($0.suffix(4)) }
        == [1_050..<1_300, 1_300..<1_550, 1_550..<1_800, 1_800..<2_050])
    output.playStale()
    #expect(player.positionMs == 1_050)
    player.stop()
  }

  @Test("device caps concurrent sessions and releases failed opens immediately (#4891)")
  func deviceCapsSessionsAndReleasesFailedOpensImmediately() async throws {
    struct OpenError: Error {}
    let device = MeetingPlaybackDevice()
    let silenceEntered = SignalLatch()
    let releaseSilence = DispatchSemaphore(value: 0)
    defer { releaseSilence.signal() }
    let retiringGraph = TestGraph()
    retiringGraph.onSilence = {
      silenceEntered.fire()
      releaseSilence.wait()
    }

    let player1 = MeetingPlaybackController(
      media: .transcript(DictationPlaybackTests.SilentAudio()), durationMs: 1_000,
      output: MeetingPlaybackEngineOutput(device: device) { retiringGraph })
    player1.play()
    await eventually("player1 playing") { player1.state == .playing }
    player1.stop()
    try await silenceEntered.wait("player1 retiring entered silence")
    // Slot 1 is now held while player1's graph is retiring.

    // Player 2 fails makeGraph(); its slot must be released immediately on failure rather than leaking.
    let player2 = MeetingPlaybackController(
      media: .transcript(DictationPlaybackTests.SilentAudio()), durationMs: 1_000,
      output: MeetingPlaybackEngineOutput(device: device) { throw OpenError() })
    player2.play()
    await eventually("player2 unavailable") { player2.state == .unavailable }

    // While slot 1 is still retiring in silence(), player3 can still acquire the 2nd slot and play.
    let player3 = MeetingPlaybackController(
      media: .transcript(DictationPlaybackTests.SilentAudio()), durationMs: 1_000,
      output: MeetingPlaybackEngineOutput(device: device) { TestGraph() })
    player3.play()
    await eventually("player3 plays without slot starvation") { player3.state == .playing }

    releaseSilence.signal()
    player3.stop()
  }
}

extension MeetingPlaybackController {
  /// A meeting player for `files`: each track's segment files and their start times on the
  /// meeting timeline.
  fileprivate convenience init(
    files: [MeetingTrackKind: [(url: URL, startMs: Int)]], durationMs: Int,
    output: MeetingPlaybackOutput, windowMs: Int = 250,
    read: @escaping Reader = MeetingPlaybackController.readWindow
  ) {
    self.init(
      media: .meeting(
        files.mapValues { list in
          list.map {
            MeetingTrackAudio.SourceFile(url: $0.url, startMs: $0.startMs, logicalFrames: nil)
          }
        }), durationMs: durationMs, output: output, windowMs: windowMs, read: read)
  }
}
