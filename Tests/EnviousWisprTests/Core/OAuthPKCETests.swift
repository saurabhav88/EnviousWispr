import EnviousWisprCore
import Testing

/// The secrets of a browser sign-in, for ChatGPT and Notion. When they are wrong, the user cannot
/// sign in, or another program can use the answer.
@Suite("Browser sign-in secrets (#5652)", .tags(.productOutcome))
struct OAuthPKCETests {
  @Test("PKCE challenge matches the RFC 7636 appendix B example")
  func pkceMatchesRFCVector() {
    #expect(
      OAuthPKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk").challenge
        == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
  }

  @Test("each sign-in gets its own 43-character secret and random token")
  func randomValuesDiffer() throws {
    let first = try OAuthPKCE.make()
    let second = try OAuthPKCE.make()
    #expect(first.verifier.count == 43)
    #expect(second.verifier.count == 43)
    #expect(first.verifier != second.verifier)

    let token = try oauthRandomToken()
    #expect(token.count == 43)
    let nextToken = try oauthRandomToken()
    #expect(token != nextToken)
    let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
    #expect(Set(token).isSubset(of: allowed))
  }
}
