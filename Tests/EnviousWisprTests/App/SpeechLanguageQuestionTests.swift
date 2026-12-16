import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import Testing

@testable import EnviousWisprAppKit

/// Class: `.productOutcome`: when these fail, a file runs on a model that does not know its
/// language (the words come out wrong), or the person is asked when nothing is wrong.
@Suite("Language check before a file (#5414)", .tags(.productOutcome))
struct SpeechLanguageQuestionTests {
  @Test("a model that knows the language runs; Automatic is never asked about")
  func runs() {
    for model in SpeechModelID.allCases {
      #expect(
        SpeechLanguageQuestion.answer(model: model, language: .auto, ready: []) == .run(.auto))
      #expect(
        SpeechLanguageQuestion.answer(model: model, language: .locked("de"), ready: [])
          == .run(.locked("de")))
    }
  }

  @Test("a model that does not know it asks, naming the first ready model that does")
  func asks() {
    // Russian: Parakeet and Whisper know it, Cohere does not.
    #expect(
      SpeechLanguageQuestion.answer(
        model: .cohereLarge, language: .locked("ru"),
        ready: [.cohereLarge, .cohereSmall, .parakeet, .whisper])
        == .ask(.init(model: .cohereLarge, languageCode: "ru", other: .parakeet)))
    // Japanese: Cohere and Whisper know it, Parakeet does not.
    #expect(
      SpeechLanguageQuestion.answer(
        model: .parakeet, language: .locked("ja"), ready: [.parakeet])
        == .ask(.init(model: .parakeet, languageCode: "ja", other: nil)))
  }
}
