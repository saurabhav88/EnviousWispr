import Testing

@testable import EnviousWisprPostProcessing

/// Number clean-up keeps the speaker's "and" (#5610) and capital letters (#5617).
///
/// **When this fails, a dictated "a card and five dollars" pastes "a card $5", "between nine and
/// eleven a m" pastes "between 9:11 AM", or "between five and ten dollars" pastes "between five
/// and $10".** One row per pass that reads a run of numbers, then the rows that must not move.
@Suite("ITN keeps the speaker's and and capitals (#5610, #5617)", .tags(.productOutcome))
struct InverseTextNormalizerAndTests {

  /// An "and" at either end of a number is the speaker's word.
  nonisolated static let kept: [(dictated: String, expected: String)] = [
    ("he gave me a card and five dollars", "he gave me a card and $5"),
    ("a coupon and 20 percent off", "a coupon and 20% off"),
    ("a quarter and five cents", "a quarter and $0.05"),
    ("cats and five point two", "cats and 5.2"),
    ("between nine and eleven a m", "between nine and 11:00 AM"),
    ("call between five and ten p m", "call between five and 10:00 PM"),
    ("cats and two hundredth", "cats and 200th"),
    ("the first and one hundred and first", "the first and 101st"),
    ("on June second nineteen ninety and we left", "on June 2, 1990 and we left"),
    ("on June second and five hundred people came", "on June second and 500 people came"),
    ("we had 15 hundred and counting", "we had 1,500 and counting"),
    ("we arrived at five and by six we left", "we arrived at five and by six we left"),
    ("it went from five to ten and", "it went from 5-10 and"),
  ]

  /// An "and" inside one number still joins it.
  nonisolated static let joined: [(dictated: String, expected: String)] = [
    ("one hundred and five dollars", "$105"),
    ("two thousand and twenty percent", "2020%"),
    ("five dollars and fifty cents", "$5.50"),
    ("it cost 100 and 5 dollars", "it cost $105"),
  ]

  /// Two amounts are never added, a range with a unit after it stays a range, and a year does not
  /// take the next clause's first word.
  nonisolated static let twoAmounts: [(dictated: String, expected: String)] = [
    ("between five and ten dollars", "between 5-10 dollars"),
    ("between five and ten percent", "between 5-10 percent"),
    ("between two thousand and three thousand dollars", "between 2,000-3,000 dollars"),
    (
      "one hundred and fifty and two hundred dollars",
      "one hundred and fifty and two hundred dollars"
    ),
    ("one thousand and two thousand dollars", "one thousand and two thousand dollars"),
    (
      "on June second two thousand and twenty one of our volunteers called",
      "on June 2, 2020 one of our volunteers called"
    ),
    (
      "on June second two thousand and twenty nine hundred people came",
      "on June 2, 2020 900 people came"
    ),
    ("we chose June second twenty twenty one of course", "we chose June 2, 2021 of course"),
  ]

  nonisolated static let speakerCase: [(dictated: String, expected: String)] = [
    ("Between five and ten dollars.", "Between 5-10 dollars."),
    ("Negative point five five five is the slope.", "Negative 0.555 is the slope."),
    ("BETWEEN FIVE AND TEN DOLLARS.", "BETWEEN 5-10 DOLLARS."),
    ("IT WAS MINUS POINT TWO FIVE.", "IT WAS NEGATIVE 0.25."),
    ("TWENTY AND CHANGE IS FINE.", "20 AND CHANGE IS FINE."),
    ("it sat minus point two five off", "it sat negative 0.25 off"),
  ]

  @Test(
    "an and before a number stays, and one number stays whole",
    arguments: kept + joined + twoAmounts + speakerCase)
  func rows(row: (dictated: String, expected: String)) {
    let got = InverseTextNormalizer().normalize(row.dictated, spokenPunctuation: true)
    #expect(got == row.expected, "\"\(row.dictated)\" gave \"\(got)\"")
  }
}
