import Foundation
import Testing

@testable import EnviousWisprAudio

@Suite("SilenceDetector boundary events")
struct SilenceDetectorBoundaryTests {
  @Test("tracker speech events define segment boundaries")
  func streamEventsDefineSegmentBoundaries() async {
    let detector = SilenceDetector()

    await detector.applyStreamBoundary(
      SpeechBoundaryTracker.Event(kind: .speechStart, sampleIndex: 4_096)
    )
    await detector.applyStreamBoundary(
      SpeechBoundaryTracker.Event(kind: .speechEnd, sampleIndex: 20_480)
    )

    let segments = await detector.speechSegments
    #expect(segments.count == 1)
    #expect(segments.first?.startSample == 4_096)
    #expect(segments.first?.endSample == 20_480)
  }

  @Test("manual stop finalizes an open stream-event segment")
  func finalizeSegmentsClosesOpenBoundary() async {
    let detector = SilenceDetector()

    await detector.applyStreamBoundary(
      SpeechBoundaryTracker.Event(kind: .speechStart, sampleIndex: 8_192)
    )
    await detector.finalizeSegments(totalSampleCount: 24_000)

    let segments = await detector.speechSegments
    #expect(segments.count == 1)
    #expect(segments.first?.startSample == 8_192)
    #expect(segments.first?.endSample == 24_000)
  }

  @Test("invalid speech end does not emit a malformed segment")
  func invalidSpeechEndDoesNotEmitSegment() async {
    let detector = SilenceDetector()

    await detector.applyStreamBoundary(
      SpeechBoundaryTracker.Event(kind: .speechStart, sampleIndex: 12_288)
    )
    await detector.applyStreamBoundary(
      SpeechBoundaryTracker.Event(kind: .speechEnd, sampleIndex: 12_288)
    )

    let segments = await detector.speechSegments
    #expect(segments.isEmpty)
  }

  // MARK: - Two-signal separation (issue #604 contract)
  //
  // These tests lock the contract that segment boundaries come from tracker
  // events while auto-stop comes from the smoothed-EMA + hangover state machine,
  // and that the two signals do not cross. If a future refactor migrates either
  // signal onto the other path, these tests must be updated deliberately.

  /// Deterministic config for state-machine tests: emaAlpha=1.0 means the
  /// smoothed probability equals the raw input, so a single high-probability
  /// chunk transitions idle → speech and a single zero-probability chunk
  /// transitions speech → hangover.
  private static let lockingTestConfig = SmoothedVADConfig(
    emaAlpha: 1.0,
    onsetThreshold: 0.5,
    offsetThreshold: 0.4,
    onsetConfirmationChunks: 1,
    hangoverChunks: 3,
    prebufferChunks: 0,
    energyGateThreshold: 0.0
  )

  @Test("auto-stop fires from the smoothed-EMA path with no stream events")
  func autoStopFiresFromSmoothedEMAPath() async {
    let detector = SilenceDetector(
      silenceTimeout: 0.5, vadConfig: Self.lockingTestConfig)

    let enteredSpeech = await detector.advanceStateMachine(
      rawProbability: 1.0, samplesInChunk: SilenceDetector.chunkSize)
    #expect(enteredSpeech == false)
    let speechDetected = await detector.speechDetected
    #expect(speechDetected == true)

    var sawAutoStop = false
    for _ in 0..<32 {
      let stop = await detector.advanceStateMachine(
        rawProbability: 0.0, samplesInChunk: SilenceDetector.chunkSize)
      if stop {
        sawAutoStop = true
        break
      }
    }
    #expect(sawAutoStop == true, "smoothed-EMA hangover must drive auto-stop")
  }

  @Test("smoothed-EMA hangover does NOT append to speechSegments")
  func autoStopDoesNotProduceSegments() async {
    let detector = SilenceDetector(
      silenceTimeout: 0.5, vadConfig: Self.lockingTestConfig)

    _ = await detector.advanceStateMachine(
      rawProbability: 1.0, samplesInChunk: SilenceDetector.chunkSize)

    var sawAutoStop = false
    for _ in 0..<32 {
      let stop = await detector.advanceStateMachine(
        rawProbability: 0.0, samplesInChunk: SilenceDetector.chunkSize)
      if stop {
        sawAutoStop = true
        break
      }
    }
    #expect(sawAutoStop == true, "precondition: auto-stop must have fired")

    let segments = await detector.speechSegments
    #expect(
      segments.isEmpty,
      "smoothed-EMA hangover must NOT close segments — that's the event path's job")
  }

  @Test("event-opened segment survives auto-stop; finalize closes it")
  func eventStartSurvivesAutoStopAndFinalizeCloses() async {
    let detector = SilenceDetector(
      silenceTimeout: 0.5, vadConfig: Self.lockingTestConfig)

    await detector.applyStreamBoundary(
      SpeechBoundaryTracker.Event(kind: .speechStart, sampleIndex: 1_024)
    )

    _ = await detector.advanceStateMachine(
      rawProbability: 1.0, samplesInChunk: SilenceDetector.chunkSize)

    for _ in 0..<32 {
      let stop = await detector.advanceStateMachine(
        rawProbability: 0.0, samplesInChunk: SilenceDetector.chunkSize)
      if stop { break }
    }

    let preFinalize = await detector.speechSegments
    #expect(
      preFinalize.isEmpty,
      "auto-stop must leave the open segment untouched; only events or finalize close")

    await detector.finalizeSegments(totalSampleCount: 32_000)
    let postFinalize = await detector.speechSegments
    #expect(postFinalize.count == 1)
    #expect(postFinalize.first?.startSample == 1_024)
    #expect(postFinalize.first?.endSample == 32_000)
  }

  // MARK: - Energy-gate clock-alignment guard (issue #604 followup)
  //
  // `SpeechBoundaryTracker`'s sample indices come from its own clock, which only
  // advances when a chunk is given to it. Skipping the model on energy-gated
  // chunks would drift that clock away from our buffer index, producing wrong
  // SpeechSegment boundaries (found in review on 2026-05-04). The contract:
  // the model and the tracker run on EVERY chunk, before the energy gate can zero
  // the smoothed-EMA input.
  //
  // #905 replaced an earlier text-grep test with behavioral tests: a fake
  // `StreamingVad` counts each call and scripts its probabilities, so a gated
  // chunk that skips the call or the clock shows up as a segment at the wrong
  // sample from the real `processChunk`.

  @Test(
    "energy-gated quiet chunks still advance the boundary clock",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/905",
      "energy gate must not skip the per-chunk VAD streaming call"
    )
  )
  func gatedChunksStillAdvanceStreamingClock() async throws {
    let fake = FakeStreamingVad(probabilities: [0, 0, 0.9])
    // energyGateThreshold > 0 so a silent chunk (RMS 0) is energy-gated — the
    // exact case the pre-#604 bug skipped the streaming call on.
    let detector = SilenceDetector(
      vadConfig: SmoothedVADConfig(energyGateThreshold: 0.5),
      makeStreamingVad: { fake }
    )
    try await detector.prepare()

    let quiet = [Float](repeating: 0.0, count: SilenceDetector.chunkSize)
    for _ in 0..<3 { _ = await detector.processChunk(quiet) }
    await detector.finalizeSegments(totalSampleCount: 3 * SilenceDetector.chunkSize)

    #expect(fake.calls == 3)  // the model ran on every gated chunk
    // Speech in the third chunk starts at sample 8,192: the clock counted the
    // gated chunks, and the boundary used the model's ungated probability.
    let segments = await detector.speechSegments
    #expect(segments.map { $0.startSample..<$0.endSample } == [8_192..<12_288])
  }

  @Test("a non-gated (loud) chunk also advances the streaming clock")
  func loudChunkAlsoAdvancesStreamingClock() async throws {
    let fake = FakeStreamingVad(probabilities: [0, 0.9])
    let detector = SilenceDetector(
      vadConfig: SmoothedVADConfig(energyGateThreshold: 0.5),
      makeStreamingVad: { fake }
    )
    try await detector.prepare()

    // RMS 0.8 ≥ threshold 0.5 → NOT energy-gated (the adversarial other side).
    let loud = [Float](repeating: 0.8, count: SilenceDetector.chunkSize)
    _ = await detector.processChunk(loud)
    _ = await detector.processChunk(loud)
    await detector.finalizeSegments(totalSampleCount: 2 * SilenceDetector.chunkSize)

    #expect(fake.calls == 2)
    let segments = await detector.speechSegments
    #expect(segments.map { $0.startSample..<$0.endSample } == [4_096..<8_192])
  }
}

/// Counts the model calls and resets, and returns the scripted probability for
/// each call (0 past the end of the script).
final class FakeStreamingVad: StreamingVad, @unchecked Sendable {
  private let lock = NSLock()
  private let probabilities: [Float]
  private var callCount = 0
  private var resetCount = 0

  init(probabilities: [Float] = []) {
    self.probabilities = probabilities
  }

  var calls: Int { lock.withLock { callCount } }
  var resets: Int { lock.withLock { resetCount } }

  func probability(_ chunk: [Float]) throws -> Float {
    lock.withLock {
      defer { callCount += 1 }
      return callCount < probabilities.count ? probabilities[callCount] : 0
    }
  }

  func reset() {
    lock.withLock { resetCount += 1 }
  }
}
