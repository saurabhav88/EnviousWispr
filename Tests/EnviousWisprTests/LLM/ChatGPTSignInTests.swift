import Foundation
import Testing

@testable import EnviousWisprLLM

/// #5394 Sign in with ChatGPT: the page the browser opens, how the answer is judged, and the
/// requests that turn it into a usable sign-in. When one of these is wrong the person cannot sign
/// in, or their ChatGPT plan is used without their permission.
@Suite("Sign in with ChatGPT requests and callback (#5394)", .tags(.productOutcome))
struct ChatGPTSignInTests {

  private static let redirectURI = "http://127.0.0.1:49152/auth/callback"
  private static let fullScope =
    "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
  private static let rfcVerifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
  private static let rfcChallenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
  private static let now = Date(timeIntervalSince1970: 1_800_000_000)

  private static func attempt(_ kind: ChatGPTAttemptKind) -> ChatGPTAuthorizationAttempt {
    ChatGPTAuthorizationAttempt(
      kind: kind, state: "state-1", nonce: "nonce-1", pkce: ChatGPTPKCE(verifier: rfcVerifier),
      redirectURI: redirectURI, hostID: "host-1")
  }

  private static func reauthorize(
    loginHint: String? = nil, forceConsent: Bool = false
  ) -> ChatGPTAuthorizationAttempt {
    attempt(
      .reauthorize(
        clientID: "client-saved", sub: "user-1", loginHint: loginHint, forceConsent: forceConsent))
  }

  /// Decodes `a=b&c=d` the way a server does: "+" is a space. A repeated name joins its values,
  /// so a duplicate field fails the comparison.
  private static func decodePairs(_ text: String) throws -> [String: String] {
    var fields: [String: String] = [:]
    for pair in text.split(separator: "&") {
      let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      try #require(parts.count == 2)
      let decoded = parts.map {
        $0.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
      }
      let name = try #require(decoded[0])
      let value = try #require(decoded[1])
      fields[name] = fields[name].map { "\($0)|\(value)" } ?? value
    }
    return fields
  }

  private static func query(_ url: URL) throws -> [String: String] {
    let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
    return try decodePairs(try #require(components.percentEncodedQuery))
  }

  private static func form(_ request: URLRequest) throws -> [String: String] {
    let body = try #require(request.httpBody)
    return try decodePairs(String(decoding: body, as: UTF8.self))
  }

  private static func items(_ fields: KeyValuePairs<String, String>) -> [URLQueryItem] {
    fields.map { URLQueryItem(name: $0.key, value: $0.value) }
  }

  // MARK: - PKCE and random values

  @Test("PKCE challenge matches the RFC 7636 appendix B example")
  func pkceMatchesRFCVector() {
    #expect(ChatGPTPKCE(verifier: Self.rfcVerifier).challenge == Self.rfcChallenge)
  }

  @Test("each sign-in gets its own 43-character secret and random token")
  func randomValuesDiffer() throws {
    let first = try ChatGPTPKCE.make()
    let second = try ChatGPTPKCE.make()
    #expect(first.verifier.count == 43)
    #expect(second.verifier.count == 43)
    #expect(first.verifier != second.verifier)

    let token = try chatGPTRandomToken()
    #expect(token.count == 43)
    let nextToken = try chatGPTRandomToken()
    #expect(token != nextToken)
    let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
    #expect(Set(token).isSubset(of: allowed))
  }

  // MARK: - Authorize page

  @Test("first sign-in asks for a new client id and sends exactly the documented fields")
  func newRegistrationURL() throws {
    let url = Self.attempt(.newRegistration).authorizeURL
    #expect(
      url.absoluteString.hasPrefix("https://auth.openai.com/api/accounts/authorize?"))
    let query = try Self.query(url)
    // Whole-dictionary equality: also proves there is no `prompt` and no `login_hint`.
    #expect(
      query == [
        "client_id": "dynamic_agent_client",
        "agent_name_hint": "EnviousWispr",
        "response_type": "code",
        "code_challenge": Self.rfcChallenge,
        "code_challenge_method": "S256",
        "state": "state-1",
        "nonce": "nonce-1",
        "redirect_uri": Self.redirectURI,
        "scope": Self.fullScope,
        "resource": "https://api.openai.com/v1",
        "ext_agent_host_id": "host-1",
      ])
  }

  @Test("a returning account reuses its saved client id")
  func reauthorizeURL() throws {
    let query = try Self.query(Self.reauthorize().authorizeURL)
    #expect(
      query == [
        "client_id": "client-saved",
        "response_type": "code",
        "code_challenge": Self.rfcChallenge,
        "code_challenge_method": "S256",
        "state": "state-1",
        "nonce": "nonce-1",
        "redirect_uri": Self.redirectURI,
        "scope": Self.fullScope,
        "resource": "https://api.openai.com/v1",
        "ext_agent_host_id": "host-1",
      ])
  }

  @Test("login hint survives plus signs and spaces; consent is asked only when forced")
  func reauthorizeOptionalFields() throws {
    let url = Self.reauthorize(loginHint: "a+b c@example.com", forceConsent: true).authorizeURL
    let query = try Self.query(url)
    #expect(query["login_hint"] == "a+b c@example.com")
    #expect(query["prompt"] == "consent")
    #expect(url.absoluteString.contains("login_hint=a%2Bb%20c%40example.com"))

    let quiet = try Self.query(
      Self.reauthorize(loginHint: "a@example.com", forceConsent: false).authorizeURL)
    #expect(quiet["login_hint"] == "a@example.com")
    #expect(quiet["prompt"] == nil)
  }

  // MARK: - Callback

  @Test("a callback without our state is not ours, even when it reports an error")
  func foreignCallbackIsIgnored() {
    let attempt = Self.attempt(.newRegistration)
    #expect(attempt.evaluate(queryItems: []) == .ignore)
    #expect(
      attempt.evaluate(queryItems: Self.items(["code": "c", "client_id": "client-new"]))
        == .ignore)
    #expect(
      attempt.evaluate(
        queryItems: Self.items(["state": "other", "code": "c", "client_id": "client-new"]))
        == .ignore)
    #expect(
      attempt.evaluate(queryItems: Self.items(["state": "other", "error": "access_denied"]))
        == .ignore)
    #expect(attempt.evaluate(queryItems: [URLQueryItem(name: "state", value: nil)]) == .ignore)
  }

  @Test("cancelling and provider errors are told apart")
  func errorsAreClassified() {
    let attempt = Self.attempt(.newRegistration)
    #expect(
      attempt.evaluate(queryItems: Self.items(["state": "state-1", "error": "access_denied"]))
        == .failed(.denied))
    #expect(
      attempt.evaluate(queryItems: Self.items(["state": "state-1", "error": "server_error"]))
        == .failed(.providerError))
    // An error wins over a code in the same callback.
    #expect(
      attempt.evaluate(
        queryItems: Self.items([
          "state": "state-1", "error": "server_error", "code": "c", "client_id": "client-new",
        ])) == .failed(.providerError))
  }

  @Test("a callback without a code fails")
  func missingCode() {
    let attempt = Self.attempt(.newRegistration)
    #expect(
      attempt.evaluate(queryItems: Self.items(["state": "state-1", "client_id": "client-new"]))
        == .failed(.missingCode))
    #expect(
      attempt.evaluate(
        queryItems: Self.items(["state": "state-1", "code": "", "client_id": "client-new"]))
        == .failed(.missingCode))
  }

  @Test("first sign-in needs the newly issued client id")
  func newRegistrationClientID() {
    let attempt = Self.attempt(.newRegistration)
    #expect(
      attempt.evaluate(queryItems: Self.items(["state": "state-1", "code": "c"]))
        == .failed(.missingClientID))
    #expect(
      attempt.evaluate(
        queryItems: Self.items([
          "state": "state-1", "code": "c", "client_id": "dynamic_agent_client",
        ])) == .failed(.missingClientID))
    #expect(
      attempt.evaluate(
        queryItems: Self.items(["state": "state-1", "code": "c", "client_id": "client-new"]))
        == .exchange(code: "c", clientID: "client-new"))
  }

  @Test("a returning account keeps its saved client id and refuses a different one")
  func reauthorizeClientID() {
    let attempt = Self.reauthorize()
    #expect(
      attempt.evaluate(queryItems: Self.items(["state": "state-1", "code": "c"]))
        == .exchange(code: "c", clientID: "client-saved"))
    #expect(
      attempt.evaluate(
        queryItems: Self.items(["state": "state-1", "code": "c", "client_id": "client-saved"]))
        == .exchange(code: "c", clientID: "client-saved"))
    #expect(
      attempt.evaluate(
        queryItems: Self.items(["state": "state-1", "code": "c", "client_id": "client-other"]))
        == .failed(.clientIDMismatch))
  }

  // MARK: - Token requests

  private static func expectFormPost(
    _ request: URLRequest, to url: String, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    #expect(request.url?.absoluteString == url, sourceLocation: sourceLocation)
    #expect(request.httpMethod == "POST", sourceLocation: sourceLocation)
    #expect(
      request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded",
      sourceLocation: sourceLocation)
  }

  @Test("code exchange sends exactly the documented fields")
  func exchangeRequest() throws {
    let request = ChatGPTAuth.exchangeRequest(
      code: "co+de/1 =&x", clientID: "client-new", verifier: Self.rfcVerifier,
      redirectURI: Self.redirectURI)
    Self.expectFormPost(request, to: "https://auth.openai.com/api/accounts/oauth/token")
    let fields = try Self.form(request)
    #expect(
      fields == [
        "grant_type": "authorization_code",
        "client_id": "client-new",
        "code": "co+de/1 =&x",
        "code_verifier": Self.rfcVerifier,
        "redirect_uri": Self.redirectURI,
        "resource": "https://api.openai.com/v1",
      ])
  }

  @Test("refresh sends exactly the documented fields, with no scope")
  func refreshRequest() throws {
    let request = ChatGPTAuth.refreshRequest(clientID: "client-new", refreshToken: "rt+1/2==")
    Self.expectFormPost(request, to: "https://auth.openai.com/api/accounts/oauth/token")
    let fields = try Self.form(request)
    #expect(
      fields == [
        "grant_type": "refresh_token",
        "client_id": "client-new",
        "refresh_token": "rt+1/2==",
        "resource": "https://api.openai.com/v1",
      ])
  }

  @Test("sign-out revokes the refresh token")
  func revokeRequest() throws {
    let request = ChatGPTAuth.revokeRequest(clientID: "client-new", refreshToken: "rt-1")
    Self.expectFormPost(request, to: "https://auth.openai.com/api/accounts/oauth/revoke")
    let fields = try Self.form(request)
    #expect(
      fields == [
        "token": "rt-1",
        "token_type_hint": "refresh_token",
        "client_id": "client-new",
      ])
  }

  // MARK: - Token responses

  private static func parse(_ json: String) throws -> ChatGPTTokenSet {
    try ChatGPTAuth.parseTokenResponse(Data(json.utf8), now: now)
  }

  @Test("a full token response is read")
  func parseFullResponse() throws {
    let tokens = try Self.parse(
      """
      {"access_token":"at-1","refresh_token":"rt-1","id_token":"id-1","token_type":"Bearer",
       "expires_in":900,"scope":"openid chatgpt.tokens.use.direct"}
      """)
    #expect(tokens.accessToken == "at-1")
    #expect(tokens.refreshToken == "rt-1")
    #expect(tokens.idToken == "id-1")
    #expect(tokens.expiresAt == Self.now.addingTimeInterval(900))
    #expect(tokens.scopes == ["openid", "chatgpt.tokens.use.direct"])
    #expect(tokens.planUseGranted)
  }

  @Test(
    "a response without an access token is refused",
    arguments: [#"{"refresh_token":"rt-1"}"#, #"{"access_token":""}"#, "[]", "not json"])
  func missingAccessToken(body: String) {
    #expect(throws: ChatGPTAuthError.malformedTokenResponse) {
      _ = try Self.parse(body)
    }
  }

  @Test("lifetime may be text, and defaults to an hour when absent or unusable")
  func lifetimes() throws {
    let text = try Self.parse(#"{"access_token":"a","expires_in":"1200"}"#)
    #expect(text.expiresAt == Self.now.addingTimeInterval(1200))
    let absent = try Self.parse(#"{"access_token":"a"}"#)
    #expect(absent.expiresAt == Self.now.addingTimeInterval(3600))
    let unusable = try Self.parse(#"{"access_token":"a","expires_in":"nan"}"#)
    #expect(unusable.expiresAt == Self.now.addingTimeInterval(3600))
  }

  @Test("plan use follows the granted scope; a missing scope field means all were granted")
  func planUse() throws {
    let absent = try Self.parse(#"{"access_token":"a"}"#)
    #expect(absent.planUseGranted)
    #expect(absent.scopes == Set(Self.fullScope.components(separatedBy: " ")))
    #expect(absent.refreshToken == nil)
    #expect(absent.idToken == nil)

    let withheld = try Self.parse(
      #"{"access_token":"a","scope":"openid profile email offline_access resource.invoke"}"#)
    #expect(withheld.planUseGranted == false)
    let empty = try Self.parse(#"{"access_token":"a","scope":""}"#)
    #expect(empty.planUseGranted == false)
  }

  @Test("the error code is found in both shapes the endpoint uses")
  func errorCodes() {
    func code(_ json: String) -> String? {
      ChatGPTAuth.errorCode(fromTokenErrorBody: Data(json.utf8))
    }
    #expect(
      code(#"{"error":"invalid_grant","error_description":"expired"}"#) == "invalid_grant")
    #expect(
      code(#"{"error":{"code":"token_revoked","message":"gone"}}"#) == "token_revoked")
    #expect(code(#"{"error":{"message":"no code"}}"#) == nil)
    #expect(code(#"{"message":"no error"}"#) == nil)
    #expect(code("<html>502</html>") == nil)
  }
}
