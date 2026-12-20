import CryptoKit
import Foundation
import Testing

@testable import EnviousWisprServices

/// #4528 B2 (plan §11): the rules the website publishes are the rules the app ships.
///
/// **Drift Guard.** When this fails, the website copy of `setup-rules.json` differs from the app's
/// bundled copy, so a Mac that downloads it would get advice the release was never tested with.
/// Its signature must verify with the pinned production key. Publication itself is verified after
/// deployment (chunk H).
@Suite(.tags(.driftGuard))
struct SetupRulesFileTests {
  private static let bundled = "Sources/EnviousWisprServices/Resources/setup-rules.json"
  private static let website = "website/public/setup-rules.json"
  private static let bundledSecond = "Sources/EnviousWisprServices/Resources/setup-rules-2.json"
  private static let websiteSecond = "website/public/setup-rules-2.json"
  /// SHA-256 of `setup-rules.json` as apps before #5414 download it. It must not change: those
  /// apps keep reading that address, and this build only carries the file.
  private static let firstFileSHA256 =
    "926cccedb5defff5b718a07e64f55e44e1a5a7b2bb9f3f915d78e088867d0186"

  @Test("the website rules file is byte-identical to the bundled file")
  func websiteMatchesBundled() throws {
    let a = try Data(contentsOf: RepoRoot.url.appending(path: Self.bundled))
    let b = try Data(contentsOf: RepoRoot.url.appending(path: Self.website))
    #expect(!a.isEmpty)
    #expect(
      a == b, "\(Self.website) differs from \(Self.bundled); copy the bundled file and re-sign")
  }

  @Test("the website rules file carries a valid signature from the pinned production key")
  func websiteSignatureVerifies() throws {
    let payload = try Data(contentsOf: RepoRoot.url.appending(path: Self.website))
    let signature = try Data(contentsOf: RepoRoot.url.appending(path: Self.website + ".sig"))
    // The app's own verifier and the key the app pins: what a downloading Mac will check.
    try SetupRulesSignature.verify(
      payload: payload, signatureText: signature,
      publicKeyBase64: PinnedSetupRulesKey.publicKeyBase64)
    // A one-byte change must fail, so the pass above is not a verifier that accepts anything.
    var tampered = payload
    tampered[tampered.startIndex] ^= 0x01
    #expect(throws: SetupRulesSignature.Failure.signatureMismatch) {
      try SetupRulesSignature.verify(
        payload: tampered, signatureText: signature,
        publicKeyBase64: PinnedSetupRulesKey.publicKeyBase64)
    }
  }

  @Test("the website rules file validates as rules")
  func websiteRulesValidate() throws {
    let data = try Data(contentsOf: RepoRoot.url.appending(path: Self.website))
    let rules = try SetupRules.validated(from: data)
    // The first address's file keeps two engines; only the second file offers Cohere.
    #expect(rules.speechChoice.map(\.pick) == ["parakeet", "whisper"])
  }

  @Test("the first rules file is untouched: its bytes match the pinned hash")
  func firstFileIsUntouched() throws {
    let bundled = try Data(contentsOf: RepoRoot.url.appending(path: Self.bundled))
    let digest = SHA256.hash(data: bundled).map { String(format: "%02x", $0) }.joined()
    #expect(digest == Self.firstFileSHA256)
  }

  @Test("the bundled second rules file is the built-in rules, and offers Cohere")
  func secondFileMatchesBuiltIn() throws {
    let data = try Data(contentsOf: RepoRoot.url.appending(path: Self.bundledSecond))
    let rules = try SetupRules.validated(from: data)
    #expect(rules == SetupRules.builtIn)
    #expect(rules.speechChoice.map(\.pick).contains("cohere-large"))
    #expect(try SetupRules.bundled() == rules)
  }

  @Test("the website second rules file is byte-identical to the bundled second file")
  func websiteSecondMatchesBundled() throws {
    let a = try Data(contentsOf: RepoRoot.url.appending(path: Self.bundledSecond))
    let b = try Data(contentsOf: RepoRoot.url.appending(path: Self.websiteSecond))
    #expect(!a.isEmpty)
    #expect(
      a == b, "\(Self.websiteSecond) differs from \(Self.bundledSecond); rerun publish-second.sh")
  }

  @Test("the website second rules file carries a valid signature from the pinned production key")
  func websiteSecondSignatureVerifies() throws {
    let payload = try Data(contentsOf: RepoRoot.url.appending(path: Self.websiteSecond))
    let signature = try Data(contentsOf: RepoRoot.url.appending(path: Self.websiteSecond + ".sig"))
    try SetupRulesSignature.verify(
      payload: payload, signatureText: signature,
      publicKeyBase64: PinnedSetupRulesKey.publicKeyBase64)
    var tampered = payload
    tampered[tampered.startIndex] ^= 0x01
    #expect(throws: SetupRulesSignature.Failure.signatureMismatch) {
      try SetupRulesSignature.verify(
        payload: tampered, signatureText: signature,
        publicKeyBase64: PinnedSetupRulesKey.publicKeyBase64)
    }
  }

  @Test("the website second rules file validates and offers Cohere")
  func websiteSecondRulesValidate() throws {
    let data = try Data(contentsOf: RepoRoot.url.appending(path: Self.websiteSecond))
    let rules = try SetupRules.validated(from: data)
    #expect(rules == SetupRules.builtIn)
    #expect(rules.speechChoice.map(\.pick).contains("cohere-large"))
  }
}
