import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #3385: the Engine tab's words. Each row gains one short line, the full explanation behind
/// "?" keeps the English it had before, and the headings follow the founder's Q5 decision:
/// the current engine's group explains how shared settings work HERE, and never claims a
/// setting belongs only to this engine. Expected strings typed from the approved copy table
/// and the pre-#3385 source, not read from the code under test.
@Suite("Engine settings copy (#3385)", .tags(.productOutcome))
struct EngineSettingsCopyTests {
  typealias Copy = DictationSettingsCopy.Engine

  @Test("compact readiness and real installed pack counts keep honest words")
  func summaryCopy() {
    #expect(EngineSummaryCopy.ready == "Ready")
    #expect(EngineSummaryCopy.off == "Off")
    #expect(EngineSummaryCopy.installedPacks(installed: 0, total: 0) == "0 of 0 on this Mac")
    #expect(EngineSummaryCopy.installedPacks(installed: 1, total: 3) == "1 of 3 on this Mac")
    #expect(EngineSummaryCopy.installedPacks(installed: 3, total: 3) == "3 of 3 on this Mac")
  }

  @Test("headings, notes and the Change labels keep their English")
  func headings() {
    // #5414 decision 7: the headings name models, not engines.
    #expect(String(localized: Copy.sectionHeading) == "SPEECH MODEL")
    #expect(String(localized: Copy.nextRecordingNote) == "Changes apply to the next recording")
    #expect(String(localized: Copy.sharedHeading) == "APPLIES TO ALL MODELS")
    // #5414: the open model list's Close button, the search title of the keep-current place.
    #expect(String(localized: Copy.keepCurrent) == "Close")
    #expect(Copy.keepCurrent.key == "Close")
    #expect(String(localized: Copy.changeEngine) == "Change speech engine")
    #expect(String(localized: Copy.changeLanguage) == "Change dictation language")
  }

  @Test("every short line keeps its English and fits")
  func shortLines() {
    let expected: [(LocalizedStringResource, String)] = [
      (Copy.fasterFastShort, "Works during recording; may miss the last words."),
      (Copy.fasterMultilingualShort, "Works during recording with a selected language."),
      (Copy.stopOnSilenceShort, "Ends recording after you stop speaking."),
      (Copy.pauseShort, "How long a pause ends the recording."),
      (Copy.fillerShort, "Strips common filler words from transcriptions."),
      (Copy.emojiShort, "Say a phrase followed by emoji to get its symbol."),
      (Copy.punctuationShort, "Say comma or new paragraph to insert it."),
      (Copy.unloadShort, "Frees memory when you are not dictating."),
    ]
    for (resource, english) in expected {
      let actual = String(localized: resource)
      #expect(actual == english)
      #expect(actual.count <= 60, "\(actual) is \(actual.count) characters")
    }
  }

  @Test("the full explanations moved behind \"?\" keep their English")
  func helpUnchanged() {
    #expect(
      String(localized: Copy.modelSetupHelp)
        == "Whisper needs an 886 MB model download. It runs fully on your Mac, no internet needed after setup."
    )
    #expect(
      String(localized: Copy.pauseHelp)
        == "How long to wait after you stop speaking before ending the recording.")
    #expect(
      String(localized: Copy.emojiHelp)
        == "Say \"thumbs up emoji\" to get 👍. The word \"emoji\" must follow the phrase; say the phrase alone to keep the words.")
    #expect(
      String(localized: Copy.fasterPausesPreview)
        == "Turning this off lets Live Preview show words while you speak.")
    #expect(
      String(localized: Copy.fasterCohereHelp)
        == "Cohere models transcribe after you stop recording, so Faster Transcription is not available with them. To transcribe while you speak, use Parakeet, or Whisper with a language selected. To see words on screen while you speak, use Live Preview."
    )
    #expect(
      String(localized: Copy.unloadHelp)
        == "The ASR model will be unloaded from RAM after the selected idle period. The next recording will reload it (~2-5 s)."
    )
    #expect(
      String(localized: Copy.stopOnSilenceHelp)
        == "Stops recording when the silence reaches your chosen pause duration.")
  }

  @Test("no heading or note says a shared setting belongs to one engine")
  func noOnlyForThisEngine() {
    let all = [
      Copy.sectionHeading, Copy.nextRecordingNote, Copy.sharedHeading,
    ].map { String(localized: $0).lowercased() }
    #expect(all.allSatisfy { $0.contains("only for this engine") == false })
  }
}
