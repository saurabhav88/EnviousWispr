import CryptoKit
import Foundation
import Security

/// #5394: the fixed facts of OpenAI's sign-in service and the requests we send to it, in one
/// place so the browser step, the token store and the polish path cannot disagree about them.
public enum ChatGPTAuth {
  public static let issuer = "https://auth.openai.com"
  // Compile-time literals, so the unwraps cannot meet runtime data.
  public static let authorizeURL = URL(string: "https://auth.openai.com/api/accounts/authorize")!
  public static let tokenURL = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
  public static let revokeURL = URL(string: "https://auth.openai.com/api/accounts/oauth/revoke")!
  public static let jwksURL = URL(string: "https://auth.openai.com/.well-known/jwks.json")!
  public static let resource = "https://api.openai.com/v1"
  public static let scope =
    "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
  /// The scope that lets a request use the person's ChatGPT plan.
  public static let planScope = "chatgpt.tokens.use.direct"
  /// Sent only on the first sign-in; the callback answers with the client id issued to this Mac.
  public static let dynamicClientID = "dynamic_agent_client"
  public static let agentName = "EnviousWispr"
  public static let callbackPath = "/auth/callback"

  /// Access-token lifetime when the provider does not state a usable one.
  private static let defaultLifetimeSeconds: TimeInterval = 3600

  public static func exchangeRequest(
    code: String, clientID: String, verifier: String, redirectURI: String
  ) -> URLRequest {
    formRequest(
      tokenURL,
      [
        ("grant_type", "authorization_code"),
        ("client_id", clientID),
        ("code", code),
        ("code_verifier", verifier),
        ("redirect_uri", redirectURI),
        ("resource", resource),
      ])
  }

  public static func refreshRequest(clientID: String, refreshToken: String) -> URLRequest {
    formRequest(
      tokenURL,
      [
        ("grant_type", "refresh_token"),
        ("client_id", clientID),
        ("refresh_token", refreshToken),
        ("resource", resource),
      ])
  }

  public static func revokeRequest(clientID: String, refreshToken: String) -> URLRequest {
    formRequest(
      revokeURL,
      [
        ("token", refreshToken),
        ("token_type_hint", "refresh_token"),
        ("client_id", clientID),
      ])
  }

  /// The machine code from a token-endpoint error body, or nil. The endpoint usually answers
  /// `{"error": "<code>"}` and sometimes `{"error": {"code": "<code>"}}`.
  public static func errorCode(fromTokenErrorBody data: Data) -> String? {
    guard let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
      return nil
    }
    let code = body["error"] as? String ?? (body["error"] as? [String: Any])?["code"] as? String
    guard let code, code.isEmpty == false else { return nil }
    return code
  }

  public static func parseTokenResponse(_ data: Data, now: Date) throws -> ChatGPTTokenSet {
    // The decoder's own error can quote the body, so it never leaves this function.
    guard let response = try? JSONDecoder().decode(TokenResponse.self, from: data),
      response.accessToken.isEmpty == false
    else { throw ChatGPTAuthError.malformedTokenResponse }
    return ChatGPTTokenSet(
      accessToken: response.accessToken,
      refreshToken: response.refreshToken.flatMap { $0.isEmpty ? nil : $0 },
      idToken: response.idToken.flatMap { $0.isEmpty ? nil : $0 },
      expiresAt: now.addingTimeInterval(response.lifetime ?? defaultLifetimeSeconds),
      // OAuth lets the server leave `scope` out when it granted exactly what was asked.
      scopes: scopeSet(response.scope ?? scope))
  }

  private static func scopeSet(_ value: String) -> Set<String> {
    Set(value.split(separator: " ").map(String.init))
  }

  private static func formRequest(_ url: URL, _ fields: [(String, String)]) -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.httpBody = Data(encodedPairs(fields).utf8)
    return request
  }

  /// `name=value&...` with everything outside RFC 3986's unreserved set escaped. `URLComponents`
  /// leaves "+" alone, which a server reads as a space, so it cannot build these strings.
  static func encodedPairs(_ fields: [(String, String)]) -> String {
    fields.map { "\(percentEncoded($0.0))=\(percentEncoded($0.1))" }.joined(separator: "&")
  }

  private static func percentEncoded(_ value: String) -> String {
    let hex = Array("0123456789ABCDEF")
    var encoded = ""
    for byte in value.utf8 {
      switch byte {
      case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
        UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "."),
        UInt8(ascii: "_"), UInt8(ascii: "~"):
        encoded.unicodeScalars.append(Unicode.Scalar(byte))
      default:
        encoded.append("%")
        encoded.append(hex[Int(byte >> 4)])
        encoded.append(hex[Int(byte & 0x0F)])
      }
    }
    return encoded
  }

  private struct TokenResponse: Decodable {
    let accessToken: String
    let refreshToken: String?
    let idToken: String?
    /// Seconds; nil when the field is absent or not a usable number.
    let lifetime: TimeInterval?
    let scope: String?

    enum CodingKeys: String, CodingKey {
      case accessToken = "access_token"
      case refreshToken = "refresh_token"
      case idToken = "id_token"
      case expiresIn = "expires_in"
      case scope
    }

    init(from decoder: any Decoder) throws {
      let fields = try decoder.container(keyedBy: CodingKeys.self)
      accessToken = try fields.decode(String.self, forKey: .accessToken)
      refreshToken = try fields.decodeIfPresent(String.self, forKey: .refreshToken)
      idToken = try fields.decodeIfPresent(String.self, forKey: .idToken)
      scope = try fields.decodeIfPresent(String.self, forKey: .scope)
      let seconds =
        (try? fields.decode(Double.self, forKey: .expiresIn))
        ?? (try? fields.decode(String.self, forKey: .expiresIn)).flatMap(Double.init)
      lifetime = seconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }
  }
}

/// #5394: why a sign-in step could not complete. Carries no server text, so it is safe to log.
public enum ChatGPTAuthError: Error, Sendable, Equatable {
  case malformedTokenResponse
  /// The system random generator failed; a guessable secret must never be used instead.
  case randomUnavailable
}

/// #5394: the one-time secret that ties the browser sign-in to this app, so another program
/// that sees the returned code cannot use it.
public struct ChatGPTPKCE: Sendable, Equatable {
  public let verifier: String
  public let challenge: String

  public init(verifier: String) {
    self.verifier = verifier
    self.challenge = ChatGPTBase64URL.encode(Data(SHA256.hash(data: Data(verifier.utf8))))
  }

  public static func make() throws -> ChatGPTPKCE {
    ChatGPTPKCE(verifier: try chatGPTRandomToken())
  }
}

/// #5394: 32 random bytes as base64url text, for the attempt's state and nonce.
public func chatGPTRandomToken() throws -> String {
  var bytes = [UInt8](repeating: 0, count: 32)
  guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
    throw ChatGPTAuthError.randomUnavailable
  }
  return ChatGPTBase64URL.encode(Data(bytes))
}

/// #5394: a first sign-in asks OpenAI to issue this Mac a client id; a later one reuses it.
public enum ChatGPTAttemptKind: Sendable, Equatable {
  case newRegistration
  case reauthorize(clientID: String, sub: String, loginHint: String?, forceConsent: Bool)
}

/// #5394: everything one browser sign-in must remember until its callback arrives, so the
/// callback is judged against the request that started it.
public struct ChatGPTAuthorizationAttempt: Sendable, Equatable {
  public let kind: ChatGPTAttemptKind
  public let state: String
  public let nonce: String
  public let pkce: ChatGPTPKCE
  public let redirectURI: String
  public let hostID: String

  public init(
    kind: ChatGPTAttemptKind, state: String, nonce: String, pkce: ChatGPTPKCE,
    redirectURI: String, hostID: String
  ) {
    self.kind = kind
    self.state = state
    self.nonce = nonce
    self.pkce = pkce
    self.redirectURI = redirectURI
    self.hostID = hostID
  }

  /// The page to open in the browser.
  public var authorizeURL: URL {
    var fields = [
      ("response_type", "code"),
      ("code_challenge", pkce.challenge),
      ("code_challenge_method", "S256"),
      ("state", state),
      ("nonce", nonce),
      ("redirect_uri", redirectURI),
      ("scope", ChatGPTAuth.scope),
      ("resource", ChatGPTAuth.resource),
      ("ext_agent_host_id", hostID),
    ]
    switch kind {
    case .newRegistration:
      fields.append(("client_id", ChatGPTAuth.dynamicClientID))
      fields.append(("agent_name_hint", ChatGPTAuth.agentName))
    case .reauthorize(let clientID, _, let loginHint, let forceConsent):
      fields.append(("client_id", clientID))
      if let loginHint, loginHint.isEmpty == false {
        fields.append(("login_hint", loginHint))
      }
      if forceConsent {
        fields.append(("prompt", "consent"))
      }
    }
    // `encodedPairs` emits only characters a query allows, so the fallback is unreachable.
    var components = URLComponents(
      url: ChatGPTAuth.authorizeURL, resolvingAgainstBaseURL: false)
    components?.percentEncodedQuery = ChatGPTAuth.encodedPairs(fields)
    return components?.url ?? ChatGPTAuth.authorizeURL
  }
}

/// #5394: what to do with a request that reached the local callback address. Any program on the
/// Mac can call that address, so a request without our state is not an answer to our sign-in.
public enum ChatGPTCallbackVerdict: Sendable, Equatable {
  /// State missing or mismatched: not our callback. Keep waiting.
  case ignore
  case failed(ChatGPTCallbackFailure)
  /// `clientID` is the issued id to use for the exchange.
  case exchange(code: String, clientID: String)
}

/// #5394: the ways our own callback can end without a usable code. Raw values are stable names.
public enum ChatGPTCallbackFailure: String, Sendable, Equatable {
  case denied, providerError, missingCode, missingClientID, clientIDMismatch
}

extension ChatGPTAuthorizationAttempt {
  /// `queryItems` are the callback URL's query items.
  public func evaluate(queryItems: [URLQueryItem]) -> ChatGPTCallbackVerdict {
    func value(_ name: String) -> String? {
      queryItems.first { $0.name == name }.map { $0.value ?? "" }
    }
    guard let returnedState = value("state"), returnedState.isEmpty == false,
      returnedState == state
    else { return .ignore }
    if let error = value("error") {
      return .failed(error == "access_denied" ? .denied : .providerError)
    }
    guard let code = value("code"), code.isEmpty == false else { return .failed(.missingCode) }

    let returnedClientID = value("client_id")
    switch kind {
    case .newRegistration:
      guard let returnedClientID, returnedClientID.isEmpty == false,
        returnedClientID != ChatGPTAuth.dynamicClientID
      else { return .failed(.missingClientID) }
      return .exchange(code: code, clientID: returnedClientID)
    case .reauthorize(let savedClientID, _, _, _):
      if let returnedClientID, returnedClientID != savedClientID {
        return .failed(.clientIDMismatch)
      }
      return .exchange(code: code, clientID: savedClientID)
    }
  }
}

/// #5394: one answer from the token endpoint. Holds live credentials: never log or print it.
public struct ChatGPTTokenSet: Sendable, Equatable {
  public let accessToken: String
  public let refreshToken: String?
  public let idToken: String?
  public let expiresAt: Date
  public let scopes: Set<String>

  /// Whether the person allowed polishing to use their ChatGPT plan.
  public var planUseGranted: Bool { scopes.contains(ChatGPTAuth.planScope) }
}

/// #5394: base64url without padding (RFC 4648 section 5), the form PKCE, JWKS and ID tokens use.
enum ChatGPTBase64URL {
  static func encode(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  /// Nil for anything outside the base64url alphabet, padding included.
  static func decode(_ text: some StringProtocol) -> Data? {
    guard text.contains(where: { "+/=".contains($0) }) == false else { return nil }
    let standard = String(text)
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    let padding = String(repeating: "=", count: (4 - standard.utf8.count % 4) % 4)
    return Data(base64Encoded: standard + padding)
  }
}
