import CryptoKit
import Foundation
import Testing

@testable import EnviousWisprAudio

/// #2184, #1780 — the VAD model this app ships is chosen by benchmark and converted
/// from the weights we always shipped (`Sources/EnviousWispr/Resources/silero-vad-PROVENANCE.md`).
///
/// A drift guard, not product coverage: it fails when *we* change the model's name or
/// bytes, which is exactly when someone needs to re-read the measurement.
@Suite("Bundled VAD model pin", .tags(.driftGuard))
struct BundledVADModelPinTests {

  @Test("the loader asks for the benchmarked build")
  func loaderNamesThePinnedBuild() {
    #expect(BundledVADModelLoader.pinnedModelName == "silero-vad-v6.0")
  }

  @Test("the committed model file has the pinned bytes")
  func pinnedModelBytes() throws {
    let url = RepoRoot.sourceURL(
      "Sources/EnviousWispr/Resources/VAD/\(BundledVADModelLoader.pinnedModelName).bin")
    let digest = SHA256.hash(data: try Data(contentsOf: url))
      .map { String(format: "%02x", $0) }.joined()
    #expect(digest == "9b085cb6515bee81c9637d6e38fbbcf09ecec196ad57eadb47b621b362f62adc")
  }
}
