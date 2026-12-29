import Foundation
import Testing
import EnviousWisprAppKitTestSupport

@testable import EnviousWisprAudio

/// #1780: when these fail, dictation and meetings hear speech differently from the detector
/// users had until 2.6.5: a first or last word goes missing, or auto-stop does not stop the take.
///
/// The expected scores come from the Core ML file that shipped then, run by
/// `scripts/vad/make-shipped-scores.swift`, never from this code.
@Suite("Speech model against the detector that shipped before", .tags(.productOutcome))
struct SileroSpeechModelTests {
  private static let chunk = SilenceDetector.chunkSize

  private static func shippedScores() throws -> [String: [Double]] {
    let url = RepoRoot.sourceURL("Tests/Fixtures/vad-silero/shipped-coreml-scores.json")
    return try #require(
      try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [Double]])
  }

  /// The fixture's whole 4,096-sample chunks, raw (no high-pass).
  private static func chunks(of path: String, gain: Float = 1) throws -> [[Float]] {
    let samples = try VADInputConditioningFixtureTests.loadPCM16(at: RepoRoot.sourceURL(path))
    return (0..<(samples.count / chunk)).map { index in
      samples[(index * chunk)..<((index + 1) * chunk)].map { $0 * gain }
    }
  }

  /// The production factory over the checked-in weights.
  private static func model() throws -> any StreamingVad {
    try SpeechVADSettings.streamingVad(
      in: #require(Bundle(path: try PinnedVADModel.bundlePath())))
  }

  private static func scores(_ model: any StreamingVad, _ chunks: [[Float]]) throws -> [Float] {
    try chunks.map { try model.probability($0) }
  }

  @Test("every score is within 0.005 of the shipped detector, at normal level and very quiet")
  func matchesShippedScores() throws {
    let expected = try Self.shippedScores()
    try #require(expected.count == 6)
    let model = try Self.model()
    for (name, shipped) in expected {
      let parts = name.split(separator: "@")
      let gain = try #require(Float(parts[1]))
      model.reset()
      let got = try Self.scores(model, Self.chunks(of: String(parts[0]), gain: gain))
      try #require(got.count == shipped.count, "\(name): \(got.count) vs \(shipped.count)")
      let apart = zip(got, shipped).map { abs(Double($0) - $1) }.max() ?? .infinity
      #expect(apart <= 0.005, "\(name): largest difference \(apart)")
    }
  }

  @Test("after reset the same audio gives the same output again")
  func resetStartsOver() throws {
    let chunks = try Self.chunks(of: "Tests/Fixtures/vad-conditioning/fixture-noisy-cabin.wav")
    let model = try Self.model()
    let first = try Self.scores(model, chunks)
    model.reset()
    let second = try Self.scores(model, chunks)
    #expect(!first.isEmpty && first == second)
  }

  @Test("an overloaded recording does not break the scores that follow it")
  func overloadRecovers() throws {
    let speech = try Self.chunks(of: "Tests/Fixtures/vad-conditioning/fixture-noisy-mild.wav")
    let model = try Self.model()
    let loud = (0..<Self.chunk).map { $0 % 16 < 8 ? Float(8) : Float(-8) }
    #expect(try model.probability(loud).isFinite)
    let after = try Self.scores(model, speech)
    #expect(after.allSatisfy(\.isFinite) && (after.max() ?? 0) >= SpeechVADSettings.speechThreshold)
  }

  @Test("a weights file of the wrong size throws")
  func wrongWeights() throws {
    let url = TestTemporaryDirectory.url.appendingPathComponent("short-\(UUID().uuidString).bin")
    try Data(count: 400).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    #expect(throws: SileroSpeechModel.Failure.weightsSize(400)) {
      _ = try SileroSpeechModel(weights: url)
    }
  }
}

/// #1780: the real detector on the real model. When these fail, one bad sample ends speech
/// detection for the rest of a take, or a second take is cut differently from the first.
@Suite("SilenceDetector on the real model", .tags(.productOutcome))
struct SilenceDetectorRealModelTests {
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
