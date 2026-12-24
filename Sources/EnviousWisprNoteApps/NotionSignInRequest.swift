import EnviousWisprCore
import Foundation

/// The fixed facts of Notion's sign-in service, and how we write to it (#5652). The addresses are
/// part of the app, so nothing that we read while it runs can move the sign-in elsewhere.
enum NotionAuth {
  static let issuer = "https://mcp.notion.com"
  static let resource = "https://mcp.notion.com/mcp"
  // Compile-time literals, so the unwraps cannot meet runtime data.
  static let registerURL = URL(string: "https://mcp.notion.com/register")!
  static let authorizeURL = URL(string: "https://mcp.notion.com/authorize")!
  /// Gives tokens, and ends a sign-in too.
  static let tokenURL = URL(string: "https://mcp.notion.com/token")!

  static func tokenRequest(_ fields: [(String, String)]) -> URLRequest {
    post(
      Data(encoded(fields).utf8), as: "application/x-www-form-urlencoded", to: tokenURL)
  }

  static func post(_ body: Data, as type: String, to url: URL) -> URLRequest {
    var request = URLRequest(
      url: url, cachePolicy: .reloadIgnoringLocalCacheData,
      timeoutInterval: NotionTimeLimit.seconds)
    request.httpMethod = "POST"
    request.httpShouldHandleCookies = false
    request.setValue(type, forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.httpBody = body
    return request
  }

  /// Everything outside RFC 3986's unreserved characters is escaped, "+" included.
  static func encoded(_ fields: [(String, String)]) -> String {
    let unreserved = CharacterSet(
      charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
    return fields.map { name, value in
      "\(name)=\(value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")"
    }.joined(separator: "&")
  }

  /// The machine code of a refusal.
  static func errorCode(in data: Data) -> String? {
    struct Refusal: Decodable { let error: String }
    return (try? JSONDecoder().decode(Refusal.self, from: data))?.error
  }
}

/// What to do with a request that reached the sign-in's local address. Any program on the Mac can
/// call that address.
package enum NotionCallbackVerdict: Sendable, Equatable {
  /// Not Notion's answer to this sign-in. Keep waiting.
  case ignore
  case notAllowed
  case failed(NoteSendFailure)
  case exchange(code: String)
}

/// What Notion said when we traded the code for tokens.
package enum NotionCodeExchange: Sendable, Equatable {
  /// The reply that `NotionSession.signIn` takes. It holds the tokens: never log it.
  case tokenReply(Data)
  /// Our registration is not at Notion any more.
  case unknownClient
  case failed(NoteSendFailure)
}

/// One browser sign-in at Notion, kept until its answer comes, so that the answer is judged against
/// the request that started it.
package struct NotionSignInRequest: Sendable {
  package static let callbackPath = "/callback"

  package let clientID: String
  private let redirectURI: String
  private let state: String
  private let pkce: OAuthPKCE

  /// Throws when this Mac gives no random secret.
  package init(clientID: String, redirectURI: String) throws {
    self.init(
      clientID: clientID, redirectURI: redirectURI, state: try oauthRandomToken(),
      pkce: try OAuthPKCE.make())
  }

  init(clientID: String, redirectURI: String, state: String, pkce: OAuthPKCE) {
    self.clientID = clientID
    self.redirectURI = redirectURI
    self.state = state
    self.pkce = pkce
  }

  // MARK: - Registration

  /// Registers EnviousWispr on this Mac and gives its client id. Notion accepts the id again with
  /// another port in the redirect address.
  package static func register(
    redirectURI: String, http: NotionHTTP
  ) async throws(NoteSendFailure) -> String {
    struct Registration: Decodable { let client_id: String }
    let (data, status) = try await send(registration(redirectURI: redirectURI), http: http)
    guard (200..<300).contains(status) else { throw reason(forStatus: status) }
    guard let made = try? JSONDecoder().decode(Registration.self, from: data),
      made.client_id.isEmpty == false
    else { throw .appChanged }
    return made.client_id
  }

  static func registration(redirectURI: String) -> URLRequest {
    let fields: NotionJSON = [
      "client_name": "EnviousWispr",
      "redirect_uris": [.text(redirectURI)],
      "grant_types": ["authorization_code", "refresh_token"],
      "response_types": ["code"],
      "token_endpoint_auth_method": "none",
    ]
    // Texts only, so the encoder cannot fail.
    return NotionAuth.post(
      (try? JSONEncoder().encode(fields)) ?? Data(), as: "application/json",
      to: NotionAuth.registerURL)
  }

  // MARK: - Browser

  /// The page to open in the browser.
  package var authorizeURL: URL {
    var components = URLComponents(
      url: NotionAuth.authorizeURL, resolvingAgainstBaseURL: false)
    components?.percentEncodedQuery = NotionAuth.encoded([
      ("response_type", "code"),
      ("client_id", clientID),
      ("redirect_uri", redirectURI),
      ("code_challenge", pkce.challenge),
      ("code_challenge_method", "S256"),
      ("state", state),
      ("resource", NotionAuth.resource),
    ])
    // `encoded` gives only characters that a query allows, so the fallback is unreachable.
    return components?.url ?? NotionAuth.authorizeURL
  }

  /// `queryItems` are those of the address that the browser called.
  package func evaluate(queryItems: [URLQueryItem]) -> NotionCallbackVerdict {
    func values(_ name: String) -> [String] {
      queryItems.filter { $0.name == name }.map { $0.value ?? "" }
    }
    guard values("state") == [state],
      values("iss").allSatisfy({ $0 == NotionAuth.issuer })
    else { return .ignore }
    guard values("error").isEmpty else { return .notAllowed }
    let codes = values("code")
    guard codes.count == 1, codes[0].isEmpty == false else { return .failed(.appChanged) }
    return .exchange(code: codes[0])
  }

  // MARK: - Code

  /// Trades the code for tokens. A code works one time, so a lost reply is not asked for again.
  package func exchange(code: String, http: NotionHTTP) async -> NotionCodeExchange {
    let data: Data
    let status: Int
    do throws(NoteSendFailure) {
      (data, status) = try await Self.send(exchangeRequest(code: code), http: http)
    } catch {
      return .failed(error)
    }
    switch status {
    case 200: return .tokenReply(data)
    case 403: return .failed(.blockedByAdmin)
    case 400, 401:
      switch NotionAuth.errorCode(in: data) {
      case "invalid_client": return .unknownClient
      // The code is too old. A new sign-in gets a new one.
      case "invalid_grant": return .failed(.signInNeeded)
      default: return .failed(.appChanged)
      }
    default: return .failed(Self.reason(forStatus: status))
    }
  }

  func exchangeRequest(code: String) -> URLRequest {
    NotionAuth.tokenRequest([
      ("grant_type", "authorization_code"),
      ("code", code),
      ("redirect_uri", redirectURI),
      ("client_id", clientID),
      ("code_verifier", pkce.verifier),
      ("resource", NotionAuth.resource),
    ])
  }

  // MARK: - Replies

  private static func send(
    _ request: URLRequest, http: NotionHTTP
  ) async throws(NoteSendFailure) -> (Data, Int) {
    do {
      let (data, response) = try await http(request)
      return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    } catch {
      throw NotionFailure(noReply: error).reason
    }
  }

  private static func reason(forStatus status: Int) -> NoteSendFailure {
    switch status {
    case 0, 408, 429, 500...: .serverUnavailable
    default: .appChanged
    }
  }
}
