import Foundation
import Testing

import EnviousWisprCore

@testable import EnviousWisprAppKit

/// #5005: the one-time History notice names the user's translation language mid-sentence. The
/// language list capitalizes every name, so French read "Votre langue, Anglais, est déjà choisie."
/// and Spanish "Tu idioma, Inglés, ya está elegido." Both write language names in lower case there.
@Suite(
  "Translation notice writes the language name in sentence case (#5005)", .tags(.productOutcome))
struct TranslationMovedNoticeLanguageCaseTests {

  @Test("French and Spanish use the lower-case name inside the sentence")
  func lowerCaseWhereTheLanguageWritesIt() {
    #expect(
      TranslationMovedCopy.sentenceLanguageName(code: "en", listName: "Anglais", appLanguage: "fr")
        == "anglais")
    #expect(
      TranslationMovedCopy.sentenceLanguageName(code: "en", listName: "Inglés", appLanguage: "es")
        == "inglés")
    #expect(
      TranslationMovedCopy.sentenceLanguageName(code: "de", listName: "Alemán", appLanguage: "es")
        == "alemán")
  }

  @Test("German and English keep their capital letter")
  func capitalWhereTheLanguageWritesIt() {
    #expect(
      TranslationMovedCopy.sentenceLanguageName(code: "en", listName: "Englisch", appLanguage: "de")
        == "Englisch")
    #expect(
      TranslationMovedCopy.sentenceLanguageName(code: "es", listName: "Spanish", appLanguage: "en")
        == "Spanish")
  }

  @Test("A name that differs by more than letter case keeps the translated list name")
  func otherDifferencesKeepTheListName() {
    #expect(
      TranslationMovedCopy.sentenceLanguageName(
        code: "zh", listName: "Chinois (mandarin)", appLanguage: "fr") == "Chinois (mandarin)")
    #expect(
      TranslationMovedCopy.sentenceLanguageName(code: "en", listName: "Anglais", appLanguage: nil)
        == "Anglais")
  }

  @Test("The banner's sentence carries the lower-case name for a saved French or Spanish target")
  func bannerSentenceUsesTheSentenceName() {
    let french = TranslationMovedCopy.body(
      target: .english, appLanguage: "fr", listName: { _ in "Anglais" })
    #expect(french.contains(", anglais,"))
    #expect(!french.contains("Anglais"))
    let spanish = TranslationMovedCopy.body(
      target: .german, appLanguage: "es", listName: { _ in "Alemán" })
    #expect(spanish.contains(", alemán,"))
    let german = TranslationMovedCopy.body(
      target: .english, appLanguage: "de", listName: { _ in "Englisch" })
    #expect(german.contains(", Englisch,"))
  }
}
