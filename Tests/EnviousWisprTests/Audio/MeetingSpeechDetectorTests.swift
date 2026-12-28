import Foundation
import Testing
import os

@testable import EnviousWisprAudio
@testable import EnviousWisprCore

/// #4254: when these fail, meeting Whisper decodes silence (and invents "Thank you."), drops
/// the start or end of what someone said, or reads speech at the wrong time.
///
/// The model is a SCRIPTED fake: the listed 4,096-sample chunks are speech, the rest silence.
/// The boundaries come from the real `SpeechBoundaryTracker`, so they sit on chunk edges, and
/// speech ends on the 7th silent chunk (1.5 s). The expected ranges are literal sample indices.
@Suite("Meeting speech detector", .tags(.productOutcome))
struct MeetingSpeechDetectorTests {
  static let chunk = MeetingSpeechDetector.chunkSize
  static let pad = AudioConstants.speechPaddingSamples

  /// Returns 0.9 for the scripted speech chunks and 0 for the rest; throws at `failAt`.
  final class Script: StreamingVad, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private let speech: Set<Int>
    private let failAt: Int?
    private(set) var firstSamples: [Float] = []
    /// Chunk index whose model call blocks until `release()`; `reached` fires as it blocks.
    private let holdAt: Int?
    let reached = BoundedWait.Signal()
    private let held = DispatchSemaphore(value: 0)
    struct Boom: Error {}

    init(speech: Set<Int> = [], failAt: Int? = nil, holdAt: Int? = nil) {
      self.speech = speech
      self.failAt = failAt
      self.holdAt = holdAt
    }

    func release() { held.signal() }

    var chunks: Int { lock.withLock { calls } }

    func probability(_ chunk: [Float]) throws -> Float {
      let n = lock.withLock { () -> Int in
        defer { calls += 1 }
        firstSamples.append(chunk.first ?? 0)
        return calls
      }
      if n == failAt { throw Boom() }
      if n == holdAt {
        reached.fire()
        if held.wait(timeout: .now() + 10) == .timedOut {
          Issue.record("the held model call was never released")
        }
      }
      return speech.contains(n) ? 0.9 : 0
    }

    func reset() {}
  }

  private func detector(_ script: Script) -> MeetingSpeechDetector {
    MeetingSpeechDetector(makeStreamingVad: { script })
  }

  private func audio(_ count: Int, _ value: Float = 0.1) -> [Float] {
    [Float](repeating: value, count: count)
  }

  // MARK: - Final pass

  @Test("no speech gives no ranges")
  func silence() async throws {
    let spans = try await detector(Script()).finalSpans(audio(5 * Self.chunk))
    #expect(spans == [])
  }

  @Test("a speech range is padded by 1,600 samples on each side")
  func padding() async throws {
    let script = Script(speech: [1, 2, 3])
    let spans = try await detector(script).finalSpans(audio(12 * Self.chunk))
    #expect(spans == [(4_096 - Self.pad)..<(16_384 + Self.pad)])
  }

  @Test("ranges whose padding touches or overlaps merge; farther ones stay apart")
  func merging() {
    // Given directly: a 1.5 s pause ends speech, so detected ranges are never this close.
    let spans = MeetingSpeechDetector.padded(
      [2_000..<6_000, 9_200..<14_000, 24_000..<27_000], within: 0..<(8 * Self.chunk))
    #expect(spans == [400..<15_600, 22_400..<28_600])
  }

  @Test("speech still open at the end closes at the last real sample, clamped")
  func openAtEnd() async throws {
    let script = Script(speech: [1, 2])
    let spans = try await detector(script).finalSpans(audio(10_000))
    #expect(spans == [2_496..<10_000])
  }

  @Test("the final partial chunk is classified, and its speech is clamped to the real samples")
  func partialFinalChunk() async throws {
    // 10,000 samples: chunks 0, 1 whole; chunk 2 holds 1,808 real samples plus private padding.
    let script = Script(speech: [2])
    let spans = try await detector(script).finalSpans(audio(10_000))
    #expect(script.chunks == 3)
    #expect(spans == [6_592..<10_000])
  }

  @Test("each decode input gets a fresh detector")
  func freshPerInput() async throws {
    let script = Script(speech: [0])
    let first = try await detector(script).finalSpans(audio(Self.chunk))
    let second = try await detector(Script()).finalSpans(audio(Self.chunk))
    #expect(first == [0..<Self.chunk])
    #expect(second == [])
  }

  @Test("the model's copy is high-pass conditioned; the caller's audio is not touched")
  func conditioning() async throws {
    let script = Script()
    let samples = audio(Self.chunk, 0.5)
    _ = try await detector(script).finalSpans(samples)
    var reference = VADInputHighPass()
    #expect(script.firstSamples.first == reference.process(samples).first)
    #expect(samples.allSatisfy { $0 == 0.5 })
  }

  @Test("cancellation is cancellation, never an empty result")
  func cancellation() async {
    let script = Script()
    let task = Task { try await detector(script).finalSpans(audio(4 * Self.chunk)) }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
  }

  // MARK: - Live

  @Test("live: an unclassified suffix is unknown, never silence")
  func liveUnknownSuffix() async throws {
    let d = detector(Script())
    try await d.append(audio(5_000))
    #expect(await d.classifiedSamples == Self.chunk)
    let first = await d.liveSpeech(in: 0..<5_000)
    #expect(first.speech.isEmpty && first.classifiedEnd == Self.chunk, "904 samples wait for a whole chunk")
    try await d.append(audio(Self.chunk))
    let second = await d.liveSpeech(in: 0..<5_000)
    #expect(second.speech.isEmpty && second.classifiedEnd >= 5_000, "now all classified, all silent")
  }

  @Test("live: each sample reaches the model once, however the audio is split")
  func liveEachSampleOnce() async throws {
    let script = Script()
    let d = detector(script)
    for size in [100, 4_000, 3, 4_089, 8_192] { try await d.append(audio(size)) }
    #expect(script.chunks == (100 + 4_000 + 3 + 4_089 + 8_192) / Self.chunk)
    #expect(await d.classifiedSamples == 4 * Self.chunk)
  }

  @Test("live: open speech counts as speech, clamped to the window; closed ranges prune")
  func liveOpenAndPrune() async throws {
    // Speech in chunk 1 (ends on chunk 8), then again from chunk 10, still open.
    let script = Script(speech: [1, 10])
    let d = detector(script)
    try await d.append(audio(11 * Self.chunk))
    let both = await d.liveSpeech(in: 0..<11 * Self.chunk)
    #expect(both.speech == [2_496..<9_792, 39_360..<45_056] && both.speechOpen)
    #expect(await d.liveSpeech(in: 12_000..<20_000).speech.isEmpty)
    await d.prune(before: 12_000)
    #expect(await d.liveSpeech(in: 0..<11 * Self.chunk).speech == [39_360..<45_056])
  }

  @Test("live snapshot: closed and open speech, classified end, and padding alone is no speech")
  func liveSnapshot() async throws {
    let script = Script(speech: [1, 2])
    let d = detector(script)
    try await d.append(audio(10 * Self.chunk + 100))
    let closed = await d.liveSpeech(in: 0..<(10 * Self.chunk + 100))
    #expect(closed == MeetingLiveSpeech(speech: [2_496..<13_888], speechOpen: false, classifiedEnd: 10 * Self.chunk))
    // Cut inside the padding after the speech ended (12,288 to 13,888): nothing real is there.
    let paddingOnly = await d.liveSpeech(in: 12_488..<20_000)
    #expect(paddingOnly.speech.isEmpty, "\(paddingOnly)")
    // Any real speech inside the window counts, however short.
    #expect(await d.liveSpeech(in: 12_188..<20_000).speech == [12_188..<13_888], "100 real samples count")
    let open = Script(speech: [1])
    let o = detector(open)
    try await o.append(audio(3 * Self.chunk))
    #expect(await o.liveSpeech(in: 0..<(3 * Self.chunk)).speechOpen)
  }

  @Test("live: an error after good chunks stops the detector for good")
  func liveFailureStops() async throws {
    let d = detector(Script(failAt: 2))
    try await d.append(audio(2 * Self.chunk))
    await #expect(throws: Script.Boom.self) { try await d.append(audio(Self.chunk)) }
    await #expect(throws: MeetingSpeechDetector.DetectorError.stopped) {
      try await d.append(audio(Self.chunk))
    }
    #expect(await d.classifiedSamples == 2 * Self.chunk, "the clock never passes unprocessed audio")
  }

  // MARK: - Ordering and cancellation

  @Test("overlapping appends and finish run in call order; no chunk is classified twice")
  func overlappingCallsAreOrdered() async throws {
    let script = Script()
    // The first call is held while it loads the model, the one place it suspends.
    let reached = BoundedWait.Signal()
    let loaded = BoundedWait.Signal()
    let queued = BoundedWait.Signal()
    let d = MeetingSpeechDetector(
      makeStreamingVad: {
        reached.fire()
        try await BoundedWait.until(loaded)
        return script
      }, onWait: { queued.fire() })
    // Distinct values per chunk, so a repeat or reorder is visible in what the model saw.
    let first = audio(Self.chunk, 0.1)
    let second = audio(Self.chunk, 0.2)
    let third = audio(1_000, 0.3)
    let a = Task { try await d.append(first) }
    try await BoundedWait.until(reached)
    // The second append waits behind the held first call; finish follows it in the same task,
    // so its order is fixed. (Two separate tasks start in no guaranteed order.)
    let b = Task {
      try await d.append(second + third)
      try await d.finish()
    }
    try await BoundedWait.until(queued)
    loaded.fire()
    try await a.value
    try await b.value
    #expect(script.chunks == 3, "two whole chunks and the remainder, once each")
    let seen = script.firstSamples
    var conditioned = VADInputHighPass()
    let expected = [first, second, third + audio(Self.chunk - 1_000, 0)].map {
      conditioned.process($0).first ?? 0
    }
    #expect(seen == expected, "in call order")
    #expect(await d.classifiedSamples == 2 * Self.chunk + 1_000)
  }

  @Test("a cancelled append that would only buffer, and a cancelled finish, are cancellation")
  func cancelledBufferOnlyCalls() async throws {
    let script = Script()
    let a = detector(script)
    let append = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      try await a.append(audio(100))
    }
    await #expect(throws: CancellationError.self) { try await append.value }
    await #expect(throws: MeetingSpeechDetector.DetectorError.stopped) { try await a.finish() }
    let b = detector(script)
    let finish = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      try await b.finish()
    }
    await #expect(throws: CancellationError.self) { try await finish.value }
    await #expect(throws: MeetingSpeechDetector.DetectorError.stopped) {
      try await b.append(audio(100))
    }
    #expect(script.chunks == 0, "nothing reached the model")
  }

  @Test("cancellation during the last, partial chunk's model call is cancellation")
  func cancelDuringLastChunk() async throws {
    // 9,000 samples: chunks 0 and 1 whole, chunk 2 partial (the last); hold its model call.
    let script = Script(holdAt: 2)
    let d = detector(script)
    let task = Task { try await d.finalSpans(audio(9_000)) }
    try await BoundedWait.until(script.reached)
    task.cancel()
    script.release()
    await #expect(throws: CancellationError.self) { try await task.value }
    await #expect(throws: MeetingSpeechDetector.DetectorError.stopped) {
      try await d.append(audio(Self.chunk))
    }
  }
}
