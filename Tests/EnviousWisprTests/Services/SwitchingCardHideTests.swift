import EnviousWisprServices
import Foundation
import Testing

/// #5268: the Dismiss button on the "Switching from another dictation app?" card hides it for good, one page at
/// a time (founder reversal of the #3034 "always shown" decision).
///
/// `.productOutcome`: when this fails the card comes back after the user closed it, a fresh install
/// never shows it, or closing it on one page hides it on the other.
@MainActor
@Suite("Switching card Dismiss keeps the card hidden per page (#5268)", .tags(.productOutcome))
struct SwitchingCardHideTests {

  static func freshSuite() throws -> UserDefaults {
    try #require(TestDefaults.suite("ew.switchingCardHide.\(UUID().uuidString)"))
  }

  @Test("A new install shows the card on both pages")
  func defaultsShowTheCard() throws {
    let settings = SettingsManager(defaults: try Self.freshSuite())
    #expect(settings.switchingCardHiddenOnYourWords == false)
    #expect(settings.switchingCardHiddenOnSnippets == false)
  }

  @Test("Closing the card on one page leaves it on the other page, in both directions")
  func pagesAreIndependent() throws {
    let words = SettingsManager(defaults: try Self.freshSuite())
    words.switchingCardHiddenOnYourWords = true
    #expect(words.switchingCardHiddenOnSnippets == false)

    let snippets = SettingsManager(defaults: try Self.freshSuite())
    snippets.switchingCardHiddenOnSnippets = true
    #expect(snippets.switchingCardHiddenOnYourWords == false)
  }

  @Test("A closed card stays closed after the app starts again")
  func hiddenSurvivesRelaunch() throws {
    let suite = try Self.freshSuite()
    let first = SettingsManager(defaults: suite)
    first.switchingCardHiddenOnYourWords = true
    first.switchingCardHiddenOnSnippets = true
    let reloaded = SettingsManager(defaults: suite)
    #expect(reloaded.switchingCardHiddenOnYourWords)
    #expect(reloaded.switchingCardHiddenOnSnippets)
  }
}
