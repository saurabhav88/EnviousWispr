import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #2918 — the Working page's live counts, each either known or absent, never invented.
///
/// **When this fails, the user reads a count the run has not reached, or minutes that are not the
/// file's.** Product coverage.
@Suite(.tags(.productOutcome))
struct TranscribeFileWorkingPageTests {

  private func make(
    fraction: Double? = nil, landed: Bool = false, speakers: Int? = nil,
    done: Int? = nil, total: Int? = nil, words: Int? = nil, fileSeconds: Double = 7_208.7
  ) -> WorkingPageModel {
    WorkingPageModel.make(
      fileSeconds: fileSeconds, transcribingFraction: fraction, transcriptLanded: landed,
      speakersFound: speakers, sectionsDone: done, sectionsTotal: total, words: words)
  }

  private func value(_ model: WorkingPageModel, _ kind: WorkingPageModel.Count.Kind) -> String? {
    model.counts.first { $0.kind == kind }?.value
  }

  @MainActor
  @Test(
    "the sound bars wear the logo's colors only once the speaker step is over with under two voices",
    arguments: [
      (FileImportCoordinator.SpeakerStepState.notStarted, Int?.none, false),
      (.inProgress, nil, false),
      (.inProgress, 1, false),
      (.finished, nil, true),
      (.finished, 0, true),
      (.finished, 1, true),
      (.finished, 2, false),
    ])
  func logoColorsForOneVoice(
    step: FileImportCoordinator.SpeakerStepState, speakers: Int?, expected: Bool
  ) {
    #expect(
      TranscribeFileWorkingScene.hasOneVoice(step: step, speakersFound: speakers) == expected)
  }

  @Test("every count is absent until the run knows it, in the order the grid reads")
  func countsStartUnknown() {
    let model = make()
    #expect(model.counts.map(\.kind) == [.transcribed, .words, .speakers, .sections])
    #expect(model.counts.allSatisfy { $0.value == nil })
    #expect(model.counts.map(\.label) == ["Transcribed", "Words", "Speakers found", "Sections cleaned"])
    #expect(model.minutesReached == nil)
  }

  @Test("minutes transcribed follow the fraction, floor, and read the whole length once landed")
  func transcribedMinutes() {
    #expect(value(make(fraction: 0.5), .transcribed) == "60 of 120 min")
    #expect(value(make(fraction: 0.99), .transcribed) == "118 of 120 min", "floored")
    #expect(value(make(fraction: 1.4), .transcribed) == "120 of 120 min", "clamped")
    #expect(value(make(landed: true), .transcribed) == "120 of 120 min", "the transcript is in")
    #expect(value(make(fraction: nil), .transcribed) == nil)
  }

  /// Cloud review, #2918: the total is the SAME whole minutes the file's length shows, so a
  /// 90-second file never reads "1 min" long and "2 min" to transcribe. Under a minute there
  /// is no minute count at all.
  @Test("the minute total is the length's own whole minutes, truncated, and zero has no count")
  func minutesAgreeWithLength() {
    let ninety = make(fraction: 0.5, fileSeconds: 90)
    #expect(value(ninety, .transcribed) == "0 of 1 min")
    #expect(value(make(landed: true, fileSeconds: 90), .transcribed) == "1 of 1 min")
    #expect(make(landed: true, fileSeconds: 90).minutesReached == "1 min")
    #expect(value(make(fraction: 0.99, fileSeconds: 119), .transcribed) == "1 of 1 min")
    let short = make(fraction: 0.5, fileSeconds: 45)
    #expect(value(short, .transcribed) == nil, "no whole minute to count")
    #expect(value(make(landed: true, fileSeconds: 45), .transcribed) == "45 sec")
    #expect(make(landed: true, fileSeconds: 45).minutesReached == "45 sec")
  }

  @Test("speakers come from the coordinator's post-assembly count, never the analyzer's own outcome")
  func speakers() {
    #expect(value(make(speakers: 2), .speakers) == "2")
    #expect(value(make(speakers: 1), .speakers) == "1")
    #expect(value(make(speakers: nil), .speakers) == nil)
    // The count the page is handed comes from the ASSEMBLED result: a labeled analysis
    // that assembly downgraded (missing timings, every turn unknown) shows no count.
    #expect(FileImportCoordinator.speakersFound(in: .labeled(count: 2)) == 2)
    #expect(FileImportCoordinator.speakersFound(in: .single) == 1)
    #expect(FileImportCoordinator.speakersFound(in: .failed(.noWordTimings)) == nil)
    #expect(FileImportCoordinator.speakersFound(in: .unanalyzed) == nil)
    #expect(FileImportCoordinator.speakersFound(in: nil) == nil)
  }

  @Test("sections and words are the cleaning counter and the raw word count, formatted")
  func sectionsAndWords() {
    #expect(value(make(done: 8, total: 14), .sections) == "8 of 14")
    #expect(value(make(done: 20, total: 14), .sections) == "14 of 14", "clamped")
    #expect(value(make(done: 0, total: 0), .sections) == nil, "no count yet")
    #expect(value(make(words: 19_363), .words) == "19,363")
    #expect(value(make(words: nil), .words) == nil)
  }
}
