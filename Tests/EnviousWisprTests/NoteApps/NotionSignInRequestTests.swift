import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprNoteApps

/// When these fail, the user cannot sign in to Notion, or another program can end or take over the
/// sign-in.
@Suite("Notion sign-in requests and answer (#5652)", .tags(.productOutcome))
struct NotionSignInRequestTests {
  private static let redirectURI = "http://127.0.0.1:49152/callback"
  private static let request = NotionSignInRequest(
    clientID: "client-1", redirectURI: redirectURI, state: "state-1",
    pkce: OAuthPKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"))

  /// Decodes the way a server does: "+" is a space.
  private static func fields(_ text: String?) throws -> [String: String] {
    var components = URLComponents()
    components.percentEncodedQuery = try #require(text).replacingOccurrences(of: "+", with: "%20")
    let pairs = (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
    return Dictionary(pairs) { "\($0) and \($1)" }
  }

  private static func http(_ status: Int, _ body: String) -> NotionHTTP {
    { request in
      let url = try #require(request.url)
      let response = HTTPURLResponse(
        url: url, statusCode: status, httpVersion: nil, headerFields: nil)
      return (Data(body.utf8), try #require(response))
    }
  }

  @Test("the registration says who we are, and that we have no secret")
  func registration() throws {
    let made = NotionSignInRequest.registration(redirectURI: Self.redirectURI)
    #expect(made.url?.absoluteString == "https://mcp.notion.com/register")
    #expect(made.httpMethod == "POST")
    #expect(made.value(forHTTPHeaderField: "Content-Type") == "application/json")
    let body = try JSONSerialization.jsonObject(with: try #require(made.httpBody))
    let expected: NSDictionary = [
      "client_name": "EnviousWispr", "redirect_uris": [Self.redirectURI],
      "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"],
      "token_endpoint_auth_method": "none",
    ]
    #expect(body as? NSDictionary == expected)
  }

  @Test("the page and the exchange carry exactly the fields that Notion took")
  func fields() throws {
    let page = Self.request.authorizeURL
    #expect(page.absoluteString.hasPrefix("https://mcp.notion.com/authorize?"))
    #expect(
      try Self.fields(page.query(percentEncoded: true)) == [
        "response_type": "code", "client_id": "client-1", "redirect_uri": Self.redirectURI,
        "code_challenge": "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
        "code_challenge_method": "S256", "state": "state-1",
        "resource": "https://mcp.notion.com/mcp",
      ])

    let exchange = Self.request.exchangeRequest(code: "co+de/1 =&x")
    #expect(exchange.url?.absoluteString == "https://mcp.notion.com/token")
    #expect(exchange.httpMethod == "POST")
    #expect(
      exchange.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
    let body = try #require(exchange.httpBody)
    #expect(
      try Self.fields(String(decoding: body, as: UTF8.self)) == [
        "grant_type": "authorization_code", "code": "co+de/1 =&x",
        "redirect_uri": Self.redirectURI, "client_id": "client-1",
        "code_verifier": "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk",
        "resource": "https://mcp.notion.com/mcp",
      ])
  }

  @Test(
    "only Notion's answer to this sign-in counts",
    arguments: [
      ("code=c", NotionCallbackVerdict.ignore),
      ("state&code=c", .ignore),
      ("state=other&code=c", .ignore),
      ("state=other&error=access_denied", .ignore),
      ("state=state-1&state=other&code=c", .ignore),
      ("state=state-1&code=c&iss=https://elsewhere.example", .ignore),
      ("state=state-1&error=access_denied&iss=https://elsewhere.example", .ignore),
      ("state=state-1&error=access_denied", .notAllowed),
      ("state=state-1&error=server_error&code=c", .notAllowed),
      ("state=state-1", .failed(.appChanged)),
      ("state=state-1&code=", .failed(.appChanged)),
      ("state=state-1&code=c&code=d", .failed(.appChanged)),
      ("state=state-1&code=c", .exchange(code: "c")),
      ("state=state-1&code=c&iss=https://mcp.notion.com", .exchange(code: "c")),
    ])
  func verdict(query: String, expected: NotionCallbackVerdict) {
    var components = URLComponents()
    components.query = query
    #expect(Self.request.evaluate(queryItems: components.queryItems ?? []) == expected)
  }

  @Test(
    "what Notion says to the code tells the user what to do",
    arguments: [
      (200, "tokens", NotionCodeExchange.tokenReply(Data("tokens".utf8))),
      (401, #"{"error":"invalid_client"}"#, .unknownClient),
      (400, #"{"error":"invalid_grant"}"#, .failed(.signInNeeded)),
      (400, #"{"error":"invalid_target"}"#, .failed(.appChanged)),
      (403, "", .failed(.blockedByAdmin)),
      (307, "", .failed(.appChanged)),
      (429, "", .failed(.serverUnavailable)),
      (502, "<html>", .failed(.serverUnavailable)),
    ])
  func exchange(status: Int, body: String, expected: NotionCodeExchange) async {
    #expect(await Self.request.exchange(code: "c", http: Self.http(status, body)) == expected)
  }

  @Test("a registration gives a client id, or says why there is none")
  func register() async throws {
    func register(_ http: NotionHTTP) async throws(NoteSendFailure) -> String {
      try await NotionSignInRequest.register(redirectURI: Self.redirectURI, http: http)
    }
    #expect(try await register(Self.http(201, #"{"client_id":"client-9"}"#)) == "client-9")
    for (status, body, reason) in [
      (201, #"{"client_id":""}"#, NoteSendFailure.appChanged), (400, "", .appChanged),
      (503, "", .serverUnavailable),
    ] {
      await #expect(throws: reason) { try await register(Self.http(status, body)) }
    }
    await #expect(throws: NoteSendFailure.offline) {
      try await register { _ in throw URLError(.notConnectedToInternet) }
    }
  }
}
