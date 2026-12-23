import Foundation
import Testing

@testable import EnviousWisprPostProcessing

/// #5620: a spoken email whose host already has its dot is written as an address, and a sentence
/// about a website is left as said. One row each way for the ordered checks.
@Suite("Spoken email with a written dot (#5620)", .tags(.productOutcome))
struct InverseTextNormalizerJoinedAddressTests {
  private static let itn = InverseTextNormalizer()

  @Test(
    "each check joins or refuses",
    arguments: [
      // 1 host refusals
      ("my email is priya at northwind.com?", "my email is priya@northwind.com?"),
      ("my email is priya at northwind.com/careers", nil),
      // 3 comma, function word as host
      ("my email is priya, at northwind.com", nil),
      ("my email is priya at the.northwind.com", nil),
      // 4 half a name, and "at the rate" without a cue
      ("my email is john smith at northwind.com", nil),
      ("ask Will Smith at gmail.com", nil),
      ("Charlie Brown at gmail.com", nil),
      ("my email is will smith at gmail.com", nil),
      ("my email is grace hope smith at gmail.com", nil),
      ("my email is Vincent van Walnut at gmail.com", nil),
      ("my email is now priya at northwind.com", "my email is now priya@northwind.com"),
      ("my email is priya at the rate northwind.com", "my email is priya@northwind.com"),
      ("priya at the rate northwind.com", nil),
      // 5 not a name
      ("my email is will at northwind.com", "my email is will@northwind.com"),
      ("my email is this at northwind.com", nil),
      ("download the style.css at northwind.com", nil),
      // 6 the site's own name
      ("verbena at verbena.com", nil),
      // 7 written shape
      ("and priya.shah at northwind.com", "and priya.shah@northwind.com"),
      // 8 address cue
      ("my email is priya at northwind.com", "my email is priya@northwind.com"),
      ("my email is listed at northwind.com", nil),
      // 9 long host, 10 alone
      ("priya at mail.northwind.com", nil),
      ("priya at northwind.com", "priya@northwind.com"),
      ("login at northwind.com", nil),
      ("Download at northwind.com", nil),
      ("Apply at northwind.com.", nil),
      ("mark at northwind.com", "mark@northwind.com"),
      ("privacy at northwind.com", "privacy@northwind.com"),
      // 11 second "at"
      ("we are at priya at northwind.com", "we are at priya@northwind.com"),
      ("we are at walnut at northwind.com", nil),
      // 12 hello
      ("and hello at northwind.co", "and hello@northwind.co"),
      ("say hello at northwind.co", nil),
      // 13 letters then digits
      ("and nina88 at northwind.com", "and nina88@northwind.com"),
      ("the nina88 at northwind.com", nil),
      // 14 system mailbox
      ("and noreply at northwind.com", "and noreply@northwind.com"),
      ("the noreply at northwind.com", nil),
      // 15 person guard
      ("we met priya at northwind.com", nil),
      // 16 personal mail host
      ("and walnut at gmail.com", "and walnut@gmail.com"),
      ("the walnut at gmail.com", nil),
      ("you can search at gmail.com", nil),
      ("is there walnut at gmail.com", nil),
      ("want more? walnut at gmail.com", "want more? walnut@gmail.com"),
      // 17 not an ordinary word, 18 otherwise as said
      ("and priya at northwind.com", "and priya@northwind.com"),
      ("more about nestor at northwind.com", nil),
      ("and walnut at northwind.com", nil),
      // two addresses, the second takes the first one's cue
      (
        "cc priya at northwind.com and kamil at northwind.com",
        "cc priya@northwind.com and kamil@northwind.com"
      ),
      ("and John underscoresmith at northwind.com", "and john_smith@northwind.com"),
    ] as [(String, String?)])
  func checks(input: String, joined: String?) {
    #expect(Self.itn.joinedAddresses(input, savedAddresses: []) == joined ?? input)
  }

  @Test("a saved address joins; the same words unsaved do not")
  func savedAddress() {
    let said = "and walnut at northwind.com"
    #expect(Self.itn.normalize(said) == said)
    #expect(
      Self.itn.normalize(said, savedAddresses: ["Walnut@Northwind.com"])
        == "and walnut@northwind.com")
    // the end of a longer mailbox
    let longer = "john dash walnut at northwind.com"
    #expect(Self.itn.joinedAddresses(longer, savedAddresses: ["walnut@northwind.com"]) == longer)
  }

  @Test("without the word list only a cue or a shape joins")
  func noWordList() {
    let unlisted = "and priya at northwind.com"
    #expect(Self.itn.joinedAddresses(unlisted, savedAddresses: [], words: nil) == unlisted)
    #expect(
      Self.itn.joinedAddresses("my email is priya at northwind.com", savedAddresses: [], words: nil)
        == "my email is priya@northwind.com")
  }

  @Test(
    "the whole clean-up writes the address",
    arguments: [
      ("Priya at Northwind.com", "priya@northwind.com"),
      ("my email is priya at mail dot northwind dot com", "my email is priya@mail.northwind.com"),
      ("john underscore smith at gmail dot com", "john_smith@gmail.com"),
      ("the underscores at gmail dot com", "the underscores@gmail.com"),
    ])
  func wholeCleanUp(input: String, expected: String) {
    #expect(Self.itn.normalize(input) == expected)
  }

  @Test("the other-language route reads no spoken underscore")
  func neutralRouteUnchanged() {
    #expect(
      Self.itn.emails("john underscore smith at gmail dot com", neutral: true)
        == "john underscore smith at gmail dot com")
  }
}
