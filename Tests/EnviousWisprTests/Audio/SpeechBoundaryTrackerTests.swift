import Foundation
import Testing

@testable import EnviousWisprAudio

/// #1780: when these fail, a recording is cut at a different place than before: missing words
/// at the start or end, or speech that never closes.
///
/// The stored cases are what FluidAudio's own `streamingStateMachine` gave
/// (`Tests/Fixtures/vad-silero/README.md`), so the expected events come from outside this code.
@Suite("Speech boundary tracker", .tags(.productOutcome))
struct SpeechBoundaryTrackerTests {
  private static let chunk = SilenceDetector.chunkSize

  private struct Case {
    let minSilence: Double
    let probabilities: [Double]
    let events: [String]
  }

  private static func storedCases() throws -> [Case] {
    let url = RepoRoot.sourceURL("Tests/Fixtures/vad-silero/fluidaudio-boundaries.json")
    let raw = try #require(
      try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
    return try raw.map { entry in
      let events = try #require(entry["events"] as? [[Any]])
      return Case(
        minSilence: try #require(entry["minSilence"] as? Double),
        probabilities: try #require(entry["probabilities"] as? [Double]),
        events: events.map { $0.map { "\($0)" }.joined(separator: " ") })
    }
  }

  private static func describe(_ event: SpeechBoundaryTracker.Event, at index: Int) -> String {
    "\(index) \(event.kind == .speechStart ? "start" : "end") \(event.sampleIndex)"
  }

  @Test("every stored case gives exactly the stored events")
  func matchesStoredCases() throws {
    let cases = try Self.storedCases()
    try #require(cases.count == 24)
    for (number, stored) in cases.enumerated() {
      var tracker = SpeechBoundaryTracker()
      var got: [String] = []
      for (index, probability) in stored.probabilities.enumerated() {
        if let event = tracker.advance(
          probability: Float(probability), sampleCount: Self.chunk, minSilence: stored.minSilence)
        {
          got.append(Self.describe(event, at: index))
        }
      }
      #expect(got == stored.events, "case \(number)")
    }
  }

  @Test("skip moves the clock without an event")
  func skipMovesTheClock() {
    var tracker = SpeechBoundaryTracker()
    tracker.skip(sampleCount: 3 * Self.chunk)
    let start = tracker.advance(probability: 0.9, sampleCount: Self.chunk, minSilence: 0.5)
    #expect(start == .init(kind: .speechStart, sampleIndex: 3 * Self.chunk))
    tracker.skip(sampleCount: 2 * Self.chunk)
    // 0.5 s is 8,000 samples: the third quiet chunk is the first 8,192 past the first one.
    var events: [SpeechBoundaryTracker.Event?] = []
    for _ in 0..<3 {
      events.append(tracker.advance(probability: 0.0, sampleCount: Self.chunk, minSilence: 0.5))
    }
    #expect(events == [nil, nil, .init(kind: .speechEnd, sampleIndex: 6 * Self.chunk)])
  }
}
