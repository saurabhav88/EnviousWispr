import Testing

@testable import EnviousWisprPostProcessing

/// #5716: when this fails, an accent name is not learned, or a normal word is changed without the model.
@Suite("Names that differ only by letter marks (#5716)", .tags(.productOutcome))
struct AccentNameTests {
  @Test(
    "the measured names are pairs",
    arguments: [
      "Anaïs", "Aurélie", "Beyoncé", "Björk", "Chloé", "Dvořák", "François", "García", "Håkan",
      "Inés", "João", "José", "Jürgen", "Łukasz", "Muñoz", "Noël", "René", "Renée", "Sinéad",
      "Sofía", "Søren", "Zoë", "José García",
    ])
  func pairs(shown: String) {
    let heard = AccentName.unmarked(shown).split(separator: " ").map(\.capitalized)
    #expect(AccentName.isPair(heard: heard.joined(separator: " "), shown: shown))
  }

  @Test(
    "other differences and ordinary words are refused",
    arguments: [
      ("Muller", "Müller"), ("Nestle", "Nestlé"), ("Resume", "Résumé"), ("Expose", "Exposé"),
      ("Sara", "Sarah"), ("Brian", "Bryan"), ("Agnes", "Anaïs"), ("José", "Jose"),
      ("OBrien", "O'Brien"), ("Mueller", "Müller"), ("Bo", "Bø"), ("Gross", "Groß"),
      ("Strauss", "Strauß"), ("Jose", "josé"), ("Jose", "Jose"),
    ])
  func refused(heard: String, shown: String) {
    #expect(AccentName.isPair(heard: heard, shown: shown) == false)
  }

  @Test(
    "a place is sure only with the capitals of the saved word",
    arguments: [("Jose", true), ("jose", false), ("JOSE", false)])
  func sure(heard: String, isSure: Bool) {
    #expect(AccentName.isSure(heard: heard, saved: "José") == isSure)
  }
}
