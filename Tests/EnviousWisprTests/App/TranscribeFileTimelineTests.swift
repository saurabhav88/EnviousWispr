import Testing

@testable import EnviousWisprAppKit

/// #5613 — the Working page's timeline of the file.
///
/// **When this fails, the user sees parts of the file marked as done that are not, the wrong
/// speaker's color, or progress that steps back.** Product coverage.
@Suite(.tags(.productOutcome))
struct TranscribeFileTimelineTests {

  private typealias Part = TranscribeFileTimelineModel.Part

  private func parts(
    fraction: Double? = nil, landed: Bool = false,
    spans: [FileImportCoordinator.SpeakerSpan]? = nil, cleaning: Double? = nil,
    reportsProgress: Bool = true
  ) -> [Part] {
    TranscribeFileTimelineModel.make(
      transcribingFraction: fraction, transcriptLanded: landed, spans: spans,
      cleaningFraction: cleaning, fileSeconds: 120, reportsProgress: reportsProgress
    ).parts
  }

  @Test("the transcribed share fills from the start; the whole file once the words are in")
  func transcribed() {
    #expect(parts().count == 120)
    #expect(parts().allSatisfy { $0 == .quiet })
    let quarter = parts(fraction: 0.25)
    #expect(quarter.filter { $0 == .transcribed }.count == 30)
    #expect(quarter[29] == .transcribed && quarter[30] == .quiet)
    #expect(parts(landed: true).allSatisfy { $0 == .transcribed })
  }

  @Test("a model with no progress stays quiet until the words land")
  func noProgressModel() {
    #expect(parts(fraction: 0.5, reportsProgress: false).allSatisfy { $0 == .quiet })
    #expect(parts(landed: true, reportsProgress: false).allSatisfy { $0 == .transcribed })
  }

  @Test("each part takes the color of who talks most in it, full once its share is cleaned")
  func speakers() {
    // Part 0 is the first second: color 0 talks 0.3 s of it, color 1 the other 0.7 s.
    let spans: [FileImportCoordinator.SpeakerSpan] = [
      .init(startMs: 0, endMs: 300, colorIndex: 0),
      .init(startMs: 300, endMs: 60_000, colorIndex: 1),
      .init(startMs: 60_000, endMs: 90_000, colorIndex: 0),
    ]
    let model = parts(landed: true, spans: spans, cleaning: 0.5)
    #expect(model[0] == .speaker(colorIndex: 1, cleaned: true))
    #expect(model[59] == .speaker(colorIndex: 1, cleaned: true))
    #expect(model[60] == .speaker(colorIndex: 0, cleaned: false))
    #expect(model[100] == .speaker(colorIndex: 0, cleaned: false), "a pause keeps the turn before")
    let lateStart = parts(
      landed: true, spans: [.init(startMs: 30_000, endMs: 60_000, colorIndex: 3)])
    #expect(lateStart[0] == .speaker(colorIndex: 3, cleaned: false), "a silent start")
  }

  @Test("no part steps back as a run goes on")
  func neverBackwards() {
    let spans: [FileImportCoordinator.SpeakerSpan] = [
      .init(startMs: 0, endMs: 120_000, colorIndex: 2)
    ]
    let run = [
      parts(), parts(fraction: 0.4), parts(fraction: 1), parts(fraction: 1, landed: true),
      parts(landed: true, spans: spans), parts(landed: true, spans: spans, cleaning: 0.3),
      parts(landed: true, spans: spans, cleaning: 1),
    ]
    func rank(_ part: Part) -> Int {
      switch part {
      case .quiet: return 0
      case .transcribed: return 1
      case .speaker(_, let cleaned): return cleaned ? 3 : 2
      }
    }
    for (before, after) in zip(run, run.dropFirst()) {
      #expect(zip(before, after).allSatisfy { rank($0) <= rank($1) })
    }
  }
}
