import EnviousWisprCore
import Foundation
import Security
import Testing

@testable import EnviousWisprLLM

/// #5394 Sign in with ChatGPT: the app believes who signed in only when OpenAI signed that answer
/// for this client and this attempt. When this is wrong, someone else's account could be accepted
/// or a real sign-in refused. Keys are made in memory per test and never reach the Keychain.
@Suite("ChatGPT ID token verification (#5394)", .tags(.productOutcome))
struct ChatGPTIDTokenVerifierTests {

  private static let now = Date(timeIntervalSince1970: 1_800_000_000)
  private static let kid = "key-1"

  private let privateKey: SecKey
  /// The system's own PKCS#1 export of the public key.
  private let exportedPublicKey: Data
  private let modulus: Data
  private let exponent: Data

  init() throws {
    let attributes: [CFString: Any] = [
      kSecAttrKeyType: kSecAttrKeyTypeRSA,
      kSecAttrKeySizeInBits: 2048,
      kSecPrivateKeyAttrs: [kSecAttrIsPermanent: false] as [CFString: Any],
    ]
    let created = SecKeyCreateRandomKey(attributes as CFDictionary, nil)
    privateKey = try #require(created)
    let copied = SecKeyCopyPublicKey(privateKey)
    let publicKey = try #require(copied)
    let exported = SecKeyCopyExternalRepresentation(publicKey, nil)
    exportedPublicKey = try #require(exported) as Data

    var outer = DERReader(bytes: [UInt8](exportedPublicKey))
    var fields = DERReader(bytes: try outer.read(tag: 0x30))
    modulus = Data(try fields.read(tag: 0x02).drop(while: { $0 == 0 }))
    exponent = Data(try fields.read(tag: 0x02).drop(while: { $0 == 0 }))
  }

  /// Reads one tag-length-value element at a time; independent of the encoder under test.
  private struct DERReader {
    struct Malformed: Error {}

    var bytes: [UInt8]

    mutating func read(tag: UInt8) throws -> [UInt8] {
      guard bytes.count >= 2, bytes[0] == tag else { throw Malformed() }
      var offset = 2
      var length = Int(bytes[1])
      if length >= 0x80 {
        let lengthBytes = length & 0x7F
        guard bytes.count >= 2 + lengthBytes else { throw Malformed() }
        length = bytes[2..<(2 + lengthBytes)].reduce(0) { $0 << 8 | Int($1) }
        offset += lengthBytes
      }
      guard bytes.count >= offset + length else { throw Malformed() }
      let content = Array(bytes[offset..<(offset + length)])
      bytes.removeFirst(offset + length)
      return content
    }
  }

  // MARK: - Token building

  private static func base64URL(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  private static func segment(_ object: [String: Any]) throws -> String {
    base64URL(try JSONSerialization.data(withJSONObject: object))
  }

  /// A valid claim set with `changes` applied; a nil change removes the claim.
  private static func claims(_ changes: [String: Any?] = [:]) -> [String: Any] {
    var claims: [String: Any] = [
      "iss": "https://auth.openai.com",
      "aud": "client-1",
      "exp": 1_800_000_600,
      "nonce": "nonce-1",
      "sub": "user-1",
      "email": "person@example.com",
    ]
    for (name, value) in changes { claims[name] = value }
    return claims
  }

  private func token(
    _ claims: [String: Any] = Self.claims(), alg: String = "RS256", kid: String = Self.kid
  ) throws -> String {
    let header = try Self.segment(["alg": alg, "kid": kid, "typ": "JWT"])
    let message = "\(header).\(try Self.segment(claims))"
    let signed = SecKeyCreateSignature(
      privateKey, .rsaSignatureMessagePKCS1v15SHA256, Data(message.utf8) as CFData, nil)
    let signature = try #require(signed) as Data
    return "\(message).\(Self.base64URL(signature))"
  }

  private func keyData() throws -> Data {
    let key: [String: Any] = [
      "kty": "RSA", "kid": Self.kid, "use": "sig", "alg": "RS256",
      "n": Self.base64URL(modulus), "e": Self.base64URL(exponent),
    ]
    return try JSONSerialization.data(withJSONObject: ["keys": [key]])
  }

  private func keySet() throws -> ChatGPTJWKS { try ChatGPTJWKS(data: keyData()) }

  private func verify(_ idToken: String) throws -> ChatGPTIdentity {
    try ChatGPTIDTokenVerifier.verify(
      idToken: idToken, keys: keySet(), audience: "client-1", nonce: "nonce-1", now: Self.now)
  }

  private func expectRefused(
    _ idToken: String, _ expected: ChatGPTIDTokenError,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    #expect(throws: expected, sourceLocation: sourceLocation) {
      _ = try verify(idToken)
    }
  }

  // MARK: - Accepted

  @Test("a token OpenAI signed for this attempt gives the account and email")
  func validToken() throws {
    let identity = try verify(try token())
    #expect(identity.sub == "user-1")
    #expect(identity.email == "person@example.com")
  }

  @Test("an audience list that includes this client is accepted")
  func audienceArray() throws {
    let identity = try verify(try token(Self.claims(["aud": ["other", "client-1"]])))
    #expect(identity.sub == "user-1")
  }

  @Test("a missing or non-text email does not block sign-in")
  func emailIsOptional() throws {
    let missing = try verify(try token(Self.claims(["email": nil])))
    #expect(missing.sub == "user-1")
    #expect(missing.email == nil)
    let number = try verify(try token(Self.claims(["email": 7])))
    #expect(number.email == nil)
  }

  @Test("a token that just expired passes within the 60 second clock allowance only")
  func expiryAllowance() throws {
    let identity = try verify(try token(Self.claims(["exp": 1_800_000_000 - 59])))
    #expect(identity.sub == "user-1")
    expectRefused(try token(Self.claims(["exp": 1_800_000_000 - 60])), .expired)
    expectRefused(try token(Self.claims(["exp": 1_800_000_000 - 3600])), .expired)
  }

  @Test("a finished sign-in is saved; signing in again with another account replaces nothing")
  func completedSignIn() async throws {
    let storage = MemoryChatGPTStorage()
    let idToken = try token()
    let keys = try keyData()
    let store = ChatGPTSessionStore(
      storage: storage,
      send: { request in
        if request.url?.path.hasSuffix("jwks.json") == true { return (keys, chatGPTReply(200)) }
        let body = """
          {"access_token":"access-1","refresh_token":"refresh-1","expires_in":3600,
          "id_token":"\(idToken)","scope":"openid chatgpt.tokens.use.direct"}
          """
        return (Data(body.utf8), chatGPTReply(200))
      }, now: { Self.now })
    func attempt(_ kind: ChatGPTAttemptKind) -> ChatGPTAuthorizationAttempt {
      ChatGPTAuthorizationAttempt(
        kind: kind, state: "s", nonce: "nonce-1", pkce: OAuthPKCE(verifier: "v"),
        redirectURI: "http://127.0.0.1:1/auth/callback", hostID: "h")
    }
    let planUse = try await store.completeSignIn(
      attempt: attempt(.newRegistration), code: "c", clientID: "client-1")
    #expect(planUse)
    let signedIn = ChatGPTSessionStatus.signedIn(
      email: "person@example.com", planUse: true, block: nil)
    #expect(await store.status() == signedIn)
    let saved = storage.data

    await #expect(throws: ChatGPTSignInFailure.accountMismatch) {
      try await store.completeSignIn(
        attempt: attempt(
          .reauthorize(
            clientID: "client-1", sub: "someone-else", loginHint: nil, forceConsent: false)),
        code: "c", clientID: "client-1")
    }
    #expect(storage.data == saved)
    #expect(await store.status() == signedIn)
  }

  // MARK: - Refused

  @Test("a token for another attempt, issuer or client is refused")
  func wrongClaims() throws {
    expectRefused(try token(Self.claims(["nonce": "other"])), .wrongNonce)
    expectRefused(try token(Self.claims(["nonce": nil])), .wrongNonce)
    expectRefused(try token(Self.claims(["iss": "https://example.com"])), .wrongIssuer)
    expectRefused(try token(Self.claims(["aud": "other"])), .wrongAudience)
    expectRefused(try token(Self.claims(["aud": ["other"]])), .wrongAudience)
    expectRefused(try token(Self.claims(["sub": ""])), .missingSubject)
    expectRefused(try token(Self.claims(["sub": nil])), .missingSubject)
  }

  @Test("changing the account after signing is refused")
  func tamperedPayload() throws {
    var parts = try token().components(separatedBy: ".")
    try #require(parts.count == 3)
    parts[1] = try Self.segment(Self.claims(["sub": "someone-else"]))
    expectRefused(parts.joined(separator: "."), .badSignature)
  }

  @Test("the signature is checked before any claim")
  func signatureComesFirst() throws {
    var parts = try token().components(separatedBy: ".")
    try #require(parts.count == 3)
    parts[1] = try Self.segment(Self.claims(["iss": "https://example.com", "exp": 1]))
    expectRefused(parts.joined(separator: "."), .badSignature)
  }

  @Test("a key id we do not have is named, so fresh keys can be fetched")
  func unknownKey() throws {
    expectRefused(try token(kid: "key-2"), .unknownKey("key-2"))
  }

  @Test("the token cannot choose a weaker algorithm")
  func otherAlgorithms() throws {
    expectRefused(try token(alg: "HS256"), .unsupportedAlgorithm)
    let header = try Self.segment(["alg": "none", "kid": Self.kid])
    expectRefused("\(header).\(try Self.segment(Self.claims())).", .unsupportedAlgorithm)
  }

  @Test("text that is not a token is refused", arguments: ["", "abc", "a.b", "a.b.c", "a.b.c.d"])
  func malformedToken(text: String) {
    expectRefused(text, .malformed)
  }

  // MARK: - Key set

  @Test("the key we build is byte for byte the system's own encoding")
  func encodingMatchesSystemExport() {
    #expect(ChatGPTJWKS.pkcs1DER(modulus: modulus, exponent: exponent) == exportedPublicKey)
  }

  @Test("unusable keys are skipped without losing the good one")
  func unusableKeysAreSkipped() throws {
    let n = Self.base64URL(modulus)
    let e = Self.base64URL(exponent)
    let entries: [Any] = [
      ["kty": "EC", "kid": "ec", "crv": "P-256", "x": "AA", "y": "AA"],
      ["kty": "RSA", "kid": "encryption", "use": "enc", "n": n, "e": e],
      ["kty": "RSA", "kid": "other-alg", "alg": "RS512", "n": n, "e": e],
      ["kty": "RSA", "kid": "no-modulus", "e": e],
      ["kty": "RSA", "kid": "short", "n": "AQAB", "e": e],
      ["kty": "RSA", "n": n, "e": e],
      "not a key",
      ["kty": "RSA", "kid": "good", "n": n, "e": e],
    ]
    let keys = try ChatGPTJWKS(data: JSONSerialization.data(withJSONObject: ["keys": entries]))
    #expect(keys.contains(kid: "good"))
    for kid in ["ec", "encryption", "other-alg", "no-modulus", "short"] {
      #expect(keys.contains(kid: kid) == false, "\(kid) should be skipped")
    }
  }

  @Test("a body that is not a key set is refused", arguments: ["not json", "[]", "{}"])
  func malformedKeySet(body: String) {
    #expect(throws: ChatGPTIDTokenError.malformed) {
      _ = try ChatGPTJWKS(data: Data(body.utf8))
    }
  }
}
