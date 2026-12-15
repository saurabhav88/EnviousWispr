import Foundation
import Security

/// #5394: who signed in, read only from a verified ID token. `sub` is the stable account id;
/// the email is for display and can change.
public struct ChatGPTIdentity: Sendable, Equatable {
  public let sub: String
  public let email: String?
}

/// #5394: OpenAI's published signing keys. Holds key bytes, not `SecKey`, because `SecKey` is
/// not `Sendable`.
public struct ChatGPTJWKS: Sendable {
  /// Public keys as PKCS#1 DER, by key id.
  private let keys: [String: Data]

  /// RFC 7518 section 3.3: RS256 needs a key of 2048 bits or more.
  private static let minimumModulusBytes = 256

  /// Throws `ChatGPTIDTokenError.malformed` when `data` is not a key set. A key we cannot use is
  /// skipped, so a new key type at the provider does not break sign-in with the old ones.
  public init(data: Data) throws {
    guard let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      let entries = body["keys"] as? [Any]
    else { throw ChatGPTIDTokenError.malformed }
    var keys: [String: Data] = [:]
    for case let entry as [String: Any] in entries {
      guard entry["kty"] as? String == "RSA",
        let kid = entry["kid"] as? String, kid.isEmpty == false,
        entry["use"] == nil || entry["use"] as? String == "sig",
        entry["alg"] == nil || entry["alg"] as? String == "RS256",
        let modulus = (entry["n"] as? String).flatMap({ ChatGPTBase64URL.decode($0) }),
        let exponent = (entry["e"] as? String).flatMap({ ChatGPTBase64URL.decode($0) }),
        modulus.drop(while: { $0 == 0 }).count >= Self.minimumModulusBytes,
        exponent.contains(where: { $0 != 0 })
      else { continue }
      keys[kid] = Self.pkcs1DER(modulus: modulus, exponent: exponent)
    }
    self.keys = keys
  }

  public func contains(kid: String) -> Bool { keys[kid] != nil }

  fileprivate func publicKeyDER(kid: String) -> Data? { keys[kid] }

  /// `RSAPublicKey ::= SEQUENCE { modulus INTEGER, publicExponent INTEGER }`, the only form
  /// `SecKeyCreateWithData` accepts for an RSA public key.
  static func pkcs1DER(modulus: Data, exponent: Data) -> Data {
    derElement(tag: 0x30, derInteger(modulus) + derInteger(exponent))
  }

  /// DER integers are signed and minimal: no extra leading zeros, and one zero in front when the
  /// top bit is set so the number stays positive.
  private static func derInteger(_ value: Data) -> Data {
    var bytes = Data(value.drop(while: { $0 == 0 }))
    if (bytes.first ?? 0x80) & 0x80 != 0 { bytes.insert(0, at: bytes.startIndex) }
    return derElement(tag: 0x02, bytes)
  }

  private static func derElement(tag: UInt8, _ content: Data) -> Data {
    var element = Data([tag])
    if content.count < 0x80 {
      element.append(UInt8(content.count))
    } else {
      var length: [UInt8] = []
      var remaining = content.count
      while remaining > 0 {
        length.insert(UInt8(remaining & 0xFF), at: 0)
        remaining >>= 8
      }
      element.append(0x80 | UInt8(length.count))
      element.append(contentsOf: length)
    }
    return element + content
  }
}

/// #5394: why an ID token was refused. Sign-in must not continue after any of these.
public enum ChatGPTIDTokenError: Error, Sendable, Equatable {
  case malformed, unsupportedAlgorithm
  /// The key id is not in the key set; the caller may fetch fresh keys and try once more.
  case unknownKey(String)
  case badSignature, wrongIssuer, wrongAudience, expired, wrongNonce, missingSubject
}

/// #5394: checks that an ID token was signed by OpenAI, for this client and this sign-in attempt,
/// before anything in it is believed.
public enum ChatGPTIDTokenVerifier {
  public static func verify(
    idToken: String, keys: ChatGPTJWKS, audience: String, nonce: String, now: Date,
    skew: TimeInterval = 60
  ) throws -> ChatGPTIdentity {
    let parts = idToken.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3, let header = jsonObject(parts[0]) else {
      throw ChatGPTIDTokenError.malformed
    }
    // Only `alg` and `kid` are read before the signature is checked. The algorithm is fixed here,
    // never chosen by the token.
    guard header["alg"] as? String == "RS256" else {
      throw ChatGPTIDTokenError.unsupportedAlgorithm
    }
    guard let kid = header["kid"] as? String, let signature = ChatGPTBase64URL.decode(parts[2])
    else { throw ChatGPTIDTokenError.malformed }
    guard let keyDER = keys.publicKeyDER(kid: kid) else {
      throw ChatGPTIDTokenError.unknownKey(kid)
    }
    guard
      isValid(signature: signature, over: Data("\(parts[0]).\(parts[1])".utf8), keyDER: keyDER)
    else { throw ChatGPTIDTokenError.badSignature }

    guard let claims = jsonObject(parts[1]) else { throw ChatGPTIDTokenError.malformed }
    guard claims["iss"] as? String == ChatGPTAuth.issuer else {
      throw ChatGPTIDTokenError.wrongIssuer
    }
    let audiences =
      (claims["aud"] as? String).map { [$0] } ?? (claims["aud"] as? [String]) ?? []
    guard audiences.contains(audience) else { throw ChatGPTIDTokenError.wrongAudience }
    guard let expiry = claims["exp"] as? Double else { throw ChatGPTIDTokenError.malformed }
    guard expiry > now.timeIntervalSince1970 - skew else { throw ChatGPTIDTokenError.expired }
    guard claims["nonce"] as? String == nonce else { throw ChatGPTIDTokenError.wrongNonce }
    guard let sub = claims["sub"] as? String, sub.isEmpty == false else {
      throw ChatGPTIDTokenError.missingSubject
    }
    return ChatGPTIdentity(sub: sub, email: claims["email"] as? String)
  }

  private static func jsonObject(_ part: Substring) -> [String: Any]? {
    guard let data = ChatGPTBase64URL.decode(part) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  /// A key the system refuses to build counts as an invalid signature.
  private static func isValid(signature: Data, over message: Data, keyDER: Data) -> Bool {
    let attributes: [CFString: Any] = [
      kSecAttrKeyType: kSecAttrKeyTypeRSA,
      kSecAttrKeyClass: kSecAttrKeyClassPublic,
    ]
    guard let key = SecKeyCreateWithData(keyDER as CFData, attributes as CFDictionary, nil) else {
      return false
    }
    return SecKeyVerifySignature(
      key, .rsaSignatureMessagePKCS1v15SHA256, message as CFData, signature as CFData, nil)
  }
}
