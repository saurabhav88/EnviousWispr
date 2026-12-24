import EnviousWisprServices
import Foundation
import Testing

/// #5634: when this fails, a person who hid the video over the words of Transcribe a File finds it
/// back there after every start, or a person who never touched it does not see their video.
@MainActor
@Suite("The video over the words stays as the person left it (#5634)", .tags(.productOutcome))
struct TranscribeFileShowsVideoTests {
  @Test("it shows until it is hidden, and each choice is there after the app starts again")
  func choiceIsKept() throws {
    let suite = try #require(TestDefaults.suite("ew.transcribeFileShowsVideo.\(UUID().uuidString)"))
    let first = SettingsManager(defaults: suite)
    #expect(first.transcribeFileShowsVideo, "nothing stored yet")
    first.transcribeFileShowsVideo = false
    let second = SettingsManager(defaults: suite)
    #expect(second.transcribeFileShowsVideo == false)
    second.transcribeFileShowsVideo = true
    #expect(SettingsManager(defaults: suite).transcribeFileShowsVideo)
  }
}
