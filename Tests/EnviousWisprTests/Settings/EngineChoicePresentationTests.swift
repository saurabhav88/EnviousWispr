import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #3482 PR A, #5414: the model sizes and the default Parakeet name. When these fail, a screen
/// names a model the app does not ship or shows a download size that is not the real one.
@Suite("Engine choice presentation (#3482)", .tags(.driftGuard))
struct EngineChoicePresentationTests {
  typealias Presentation = EngineChoicePresentation

  @Test("the default name is the shipped Parakeet model")
  func modelNames() {
    #expect(Presentation.parakeetModelName == "Parakeet Ultra")
  }

  /// #3792: a model update that changes a download changes its manifest; the card must follow.
  /// Each size is read from the bundled delivery manifest, an independent source.
  @Test("each card's download size is its delivery manifest's total", arguments: [
    ("Parakeet Ultra", "parakeet-delivery-manifest.json", "632 MB"),
    ("Parakeet v3", "parakeet-v3-retired-manifest.json", "483 MB"),
  ])
  func fastDownloadSizeFollowsTheManifest(model: String, manifest: String, shown: String) throws {
    #expect(Presentation.fastDownloadBytes(parakeetModel: model) == (try Self.totalBytes(manifest)))
    #expect(
      String(
        localized: Presentation.downloadSize(
          bytes: Presentation.fastDownloadBytes(parakeetModel: model))) == shown)
  }

  @Test("the All Languages download size is the Whisper manifest's total")
  func whisperDownloadSizeFollowsTheManifest() throws {
    #expect(Presentation.whisperDownloadBytes == (try Self.totalBytes("whisper-delivery-manifest.json")))
    #expect(
      String(localized: Presentation.downloadSize(bytes: Presentation.whisperDownloadBytes))
        == "886 MB")
  }

  static func totalBytes(_ manifest: String) throws -> Int64 {
    let data = try Data(
      contentsOf: RepoRoot.sourceURL("Sources/EnviousWispr/Resources/\(manifest)"))
    let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    return try #require((object["totalBytes"] as? NSNumber)?.int64Value)
  }
}
