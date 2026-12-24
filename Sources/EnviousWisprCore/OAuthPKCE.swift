import CryptoKit
import Foundation
import Security

/// The one-time secret that ties a browser sign-in to this app, so another program that sees the
/// returned code cannot use it (RFC 7636).
public struct OAuthPKCE: Sendable, Equatable {
  public let verifier: String
  public let challenge: String

  public init(verifier: String) {
    self.verifier = verifier
    self.challenge = Base64URL.encode(Data(SHA256.hash(data: Data(verifier.utf8))))
  }

  public static func make() throws -> OAuthPKCE {
    OAuthPKCE(verifier: try oauthRandomToken())
  }
}

public enum OAuthRandomError: Error, Sendable, Equatable {
  /// The system random generator failed; a guessable secret must never be used instead.
  case unavailable
}

/// 32 random bytes as base64url text, for a sign-in's state, nonce and PKCE secret.
public func oauthRandomToken() throws -> String {
  var bytes = [UInt8](repeating: 0, count: 32)
  guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
    throw OAuthRandomError.unavailable
  }
  return Base64URL.encode(Data(bytes))
}

/// Base64url without padding (RFC 4648 section 5), the form PKCE, JWKS and ID tokens use.
package enum Base64URL {
  package static func encode(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  /// Nil for anything outside the base64url alphabet, padding included.
  package static func decode(_ text: some StringProtocol) -> Data? {
    guard text.contains(where: { "+/=".contains($0) }) == false else { return nil }
    let standard = String(text)
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    let padding = String(repeating: "=", count: (4 - standard.utf8.count % 4) % 4)
    return Data(base64Encoded: standard + padding)
  }
}
