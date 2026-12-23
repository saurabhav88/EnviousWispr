import Testing

@testable import EnviousWisprPostProcessing

@Suite("Saved email address (#5620)", .tags(.productOutcome))
struct SavedEmailAddressTests {
  @Test(
    "only a string that is exactly one address is read as one",
    arguments: [
      ("Priya.N+news@Mail.Northwind.co.uk", "priya.n+news@mail.northwind.co.uk"),
      ("lena_w at north-wind.com", "lena_w@north-wind.com"),
      ("lena at the rate northwind.com", "lena@northwind.com"),
      ("lena at the rate of northwind.com", "lena@northwind.com"),
      ("mail lena@northwind.com", nil), ("lena@northwind.com.", nil), ("lena@northwind", nil),
      ("lena at web at northwind.com", nil), ("meet at noon", nil), ("léna@northwind.com", nil),
    ] as [(String, String?)])
  func parsing(text: String, address: String?) {
    #expect(SavedEmailAddress(text)?.address == address)
  }
}
