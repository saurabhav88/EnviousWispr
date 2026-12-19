import Testing

@testable import EnviousWisprAppKit

/// Design review (Dictionary / Self-Learning): the paused note names the switch it turns on and,
/// when "Fix words it learned" is also off, the second switch the person still has to turn on.
/// Unit tests run outside the app bundle, so they read English.
@Suite("Dictionary paused note names its switches", .tags(.productOutcome))
struct DictionaryPausedNoticeTests {
  @Test("Self-Learning names Enable Dictionary on its button; other tabs keep Turn on")
  func buttonTitles() {
    #expect(DictionaryPausedNotice.turnOnTitle(for: .selfLearning) == "Enable Dictionary")
    #expect(DictionaryPausedNotice.turnOnTitle(for: .vocabularyPacks) == "Turn on")
    #expect(DictionaryPausedNotice.turnOnTitle(for: .contacts) == "Turn on")
  }

  @Test("with Fix words it learned already off, the note says to turn that on too")
  func fixOffNote() {
    let text = DictionaryPausedNotice.selfLearningFixOffText
    #expect(text.contains("Enable Dictionary"))
    #expect(text.contains("“Fix words it learned”"))
    #expect(!text.contains("resume"))
  }
}
