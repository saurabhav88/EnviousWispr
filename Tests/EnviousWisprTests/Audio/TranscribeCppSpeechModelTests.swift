import Foundation
import Testing
import os

@testable import EnviousWisprAudio
@testable import EnviousWisprTranscribeCpp

/// #1780: when these fail, dictation and meetings hear speech differently from the official
/// Silero v6.0 model: a first or last word goes missing, or auto-stop does not stop the take.
///
/// The shipped GGUF decodes committed synthetic audio on the CPU. A real model on committed
/// files, so the suite follows `VADInputConditioningFixtureTests`: real-boundary, run with
/// `scripts/xcode-test.sh --real-boundary`.
@Suite(
  "Native speech model against the official output",
  .tags(.productOutcome, .realBoundary), .realBoundaryRun)
struct TranscribeCppSpeechModelTests {
  private static let chunk = SilenceDetector.chunkSize

  private static var modelPath: String { PinnedVADModel.url.path }

  /// The official ONNX model's probability for each 512-sample frame, per fixture path.
  private static func officialFrames() throws -> [String: [Double]] {
    let url = RepoRoot.sourceURL("Tests/Fixtures/vad-silero/official-v6.0-frames.json")
    return try #require(
      try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [Double]])
  }

  /// The fixture's whole 4,096-sample chunks, raw (no high-pass).
  private static func chunks(of path: String) throws -> [[Float]] {
    let samples = try VADInputConditioningFixtureTests.loadPCM16(at: RepoRoot.sourceURL(path))
    return (0..<(samples.count / chunk)).map { Array(samples[($0 * chunk)..<(($0 + 1) * chunk)]) }
  }

  private static func frames(
    _ model: TranscribeCppSpeechModel, _ chunks: [[Float]]
  ) throws -> [Float] {
    try chunks.flatMap { try model.probabilities($0) }
  }

  @Test("every frame of the three fixtures is within 0.001 of the official model")
  func matchesOfficialFrames() throws {
    let expected = try Self.officialFrames()
    try #require(expected.count == 3)
    let model = try TranscribeCppSpeechModel(modelPath: Self.modelPath)
    for (path, official) in expected {
      model.reset()
      let got = try Self.frames(model, Self.chunks(of: path))
      try #require(got.count == official.count, "\(path): \(got.count) vs \(official.count)")
      let apart = zip(got, official).map { abs(Double($0) - $1) }.max() ?? .infinity
      #expect(apart <= 0.001, "\(path): largest difference \(apart)")
    }
  }

  @Test("after reset the same audio gives the same output again")
  func resetStartsOver() throws {
    let chunks = try Self.chunks(of: "Tests/Fixtures/vad-conditioning/fixture-noisy-cabin.wav")
    let model = try TranscribeCppSpeechModel(modelPath: Self.modelPath)
    let first = try Self.frames(model, chunks)
    model.reset()
    let second = try Self.frames(model, chunks)
    #expect(!first.isEmpty && first == second)
  }

  @Test("four models at once on four threads give equal output")
  func fourAtOnce() throws {
    let chunks = try Self.chunks(of: "Tests/Fixtures/speaker-diarization/two-voice-30s.wav")
    let path = Self.modelPath
    let outputs = OSAllocatedUnfairLock<[[Float]]>(initialState: [])
    DispatchQueue.concurrentPerform(iterations: 4) { _ in
      do {
        let model = try TranscribeCppSpeechModel(modelPath: path)
        let frames = try Self.frames(model, chunks)
        outputs.withLock { $0.append(frames) }
      } catch {
        Issue.record("\(error)")
      }
    }
    let all = outputs.withLock { $0 }
    try #require(all.count == 4)
    #expect(!all[0].isEmpty && all.allSatisfy { $0 == all[0] })
  }

  @Test("a missing model file throws")
  func missingFile() {
    #expect(throws: TranscribeCppError.self) {
      _ = try TranscribeCppSpeechModel(modelPath: "/nonexistent/silero-vad-v6.0.gguf")
    }
  }
}

/// #1780: the real detector on the real model. When these fail, one bad sample ends speech
/// detection for the rest of a take, or a second take is cut differently from the first.
@Suite("SilenceDetector on the native model", .tags(.productOutcome, .realBoundary), .realBoundaryRun)
struct SilenceDetectorNativeModelTests {
  private static let chunk = SilenceDetector.chunkSize

  /// 8 chunks of speech, 12 of silence, the same speech again.
  private static func take() throws -> [[Float]] {
    let samples = try VADInputConditioningFixtureTests.loadPCM16(
      at: RepoRoot.sourceURL("Tests/Fixtures/vad-conditioning/fixture-noisy-mild.wav"))
    try #require(samples.count >= 8 * chunk)
    let speech = (0..<8).map { Array(samples[($0 * chunk)..<(($0 + 1) * chunk)]) }
    let silence = [[Float]](repeating: [Float](repeating: 0, count: chunk), count: 12)
    return speech + silence + speech
  }

  private static func detector() async throws -> SilenceDetector {
    let bundle = try #require(Bundle(path: try PinnedVADModel.bundlePath()))
    let detector = SilenceDetector(modelBundle: bundle)
    try await detector.prepare()
    return detector
  }

  private static func segments(
    _ detector: SilenceDetector, _ chunks: [[Float]]
  ) async -> [Range<Int>] {
    await detector.reset()
    for chunk in chunks { _ = await detector.processChunk(chunk) }
    await detector.finalizeSegments(totalSampleCount: chunks.count * Self.chunk)
    return await detector.speechSegments.map { $0.startSample..<$0.endSample }
  }

  @Test("after a NaN chunk in the middle, speech is found again at the right sample")
  func recoversFromNaN() async throws {
    var chunks = try Self.take()
    // In the pause, after speech has ended: the model refuses this chunk.
    chunks[17][100] = .nan
    let found = await Self.segments(try await Self.detector(), chunks)
    try #require(found.count == 2, "\(found)")
    #expect(found[0].lowerBound == 0)
    #expect(found[1].lowerBound == 20 * Self.chunk, "\(found)")
  }

  @Test("a second take after reset gives the same segments as the first")
  func secondTakeMatchesFirst() async throws {
    let chunks = try Self.take()
    let detector = try await Self.detector()
    let first = await Self.segments(detector, chunks)
    let second = await Self.segments(detector, chunks)
    #expect(first.count == 2 && first == second, "\(first) then \(second)")
  }
}
