import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #2817 — the "Ready in about N minutes" line before a Transcribe a File run.
///
/// **When this fails, the user is promised a time the run does not keep**: a 4-minute clip
/// that takes 13 s reads "about a minute", or a two-hour file reads shorter than it runs.
/// Product coverage. The rows pin the wording for the four file durations measured on
/// 2026-09-13 (Parakeet + EG-1, Start to stored); each comment carries the run's time.
@Suite(.tags(.productOutcome))
struct FileImportEstimateTests {

  /// The pre-run text for a file, with a polisher selected unless a test says otherwise.
  private func text(_ seconds: Double, _ model: SpeechModelID = .parakeet, polishing: Bool = true)
    -> String
  {
    FileImportCoordinator.estimateText(audioSeconds: seconds, model: model, polishing: polishing)
  }

  @Test("the four measured runs read as they ran")
  func measuredRuns() {
    // Elon, 7,208.7 s of audio: 467 s measured (7.8 min); 7.6 min estimated.
    #expect(text(7_208.7) == "about 8 minutes")
    // Interview, 2,902.7 s: 176 s measured (2.9 min); 3.06 min estimated.
    #expect(text(2_902.7) == "about 3 minutes")
    // Ariana, 2,902.5 s: about 181 s measured (3.0 min).
    #expect(text(2_902.5) == "about 3 minutes")
    // Short, 240.0 s: 13 s measured; the old parts arithmetic promised "about a minute".
    #expect(text(240.0) == "under a minute")
  }

  @Test("the boundaries: the smallest 'about', and nothing chosen")
  func boundaries() {
    // 30 s of run is the rounding boundary: 473.7 s of audio at 3.8 s per minute.
    #expect(text(474) == "about a minute")
    #expect(text(473) == "under a minute")
    #expect(text(0) == "under a minute")
  }

  @Test("Clean it again promises the cleanup alone")
  func cleaningAgain() {
    #expect(FileImportCoordinator.cleaningSeconds(audioSeconds: 3_600, polishing: true) == 168)
    #expect(FileImportCoordinator.cleaningSeconds(audioSeconds: 3_600, polishing: false) == 0)
  }

  @Test("one wording for the pre-run line and the live 'left' line")
  func oneWording() {
    #expect(ImportEstimateWording.text(seconds: 29) == "under a minute")
    #expect(ImportEstimateWording.text(seconds: 30) == "about a minute")
    #expect(ImportEstimateWording.text(seconds: 89) == "about a minute")
    #expect(ImportEstimateWording.text(seconds: 90) == "about 2 minutes")
    #expect(ImportEstimateWording.text(seconds: 3_600) == "about 60 minutes")
  }

  /// Whisper is the slower engine: with a polisher its whole run is 8.6 s per audio minute
  /// (5.8 measured polish off, #5510) against Parakeet's 3.8.
  @Test("Whisper's estimate is longer than Parakeet's on the same file")
  func whisperEstimateIsLonger() {
    #expect(text(7_208.7, .whisper) == "about 17 minutes")
    #expect(text(7_208.7, .parakeet) == "about 8 minutes")
    #expect(text(2_902.5, .whisper) == "about 7 minutes")
  }

  /// #5414: speech to text alone, the "Usually about" sentence, is untouched by #5510.
  @Test("Cohere's speech-to-text time and polish-on whole run")
  func cohereEstimates() {
    // 60 minutes of speech to text only: Cohere Large at 16.6x (217 s), Small at 47x (77 s).
    #expect(FileImportCoordinator.transcriptionSeconds(audioSeconds: 3_600, model: .cohereLarge).rounded() == 217)
    #expect(FileImportCoordinator.transcriptionSeconds(audioSeconds: 3_600, model: .cohereSmall).rounded() == 77)
    #expect(text(3_600, .cohereLarge) == "about 7 minutes")
    #expect(text(3_600, .cohereSmall) == "about 5 minutes")
  }

  /// #5510: the whole-run line follows the measured M1 whole runs, so Cohere Large reads shorter
  /// than Whisper in both modes. 3,586.46 s is the tune run's file (`tune/FIGURES.md`, polish
  /// off: Parakeet 1.0, Small 1.8, Large 4.2, Whisper 5.8 s per audio minute). Expected
  /// strings are literals; polish-on adds the approximate 2.8.
  @Test("Large reads shorter than Whisper on the measured file, with and without polish")
  func wholeRunOrderMatchesMeasuredRuns() {
    let models: [SpeechModelID] = [.parakeet, .cohereSmall, .cohereLarge, .whisper]
    let off = ["about a minute", "about 2 minutes", "about 4 minutes", "about 6 minutes"]
    let on = ["about 4 minutes", "about 5 minutes", "about 7 minutes", "about 9 minutes"]
    #expect(models.map { text(3_586.46, $0, polishing: false) } == off)
    #expect(models.map { text(3_586.46, $0, polishing: true) } == on)
  }
}
