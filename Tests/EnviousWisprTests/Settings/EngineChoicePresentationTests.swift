import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #3482 PR A, #5414: the Parakeet and Whisper spec tables EnviousMeet's Transcript engine cards
/// show. Expected text is typed from the cards as they shipped before #3482
/// (SpeechEngineSettingsView at cdd03bf9), not read from the code under test.
@Suite("Engine choice presentation (#3482)", .tags(.driftGuard))
struct EngineChoicePresentationTests {
  typealias Presentation = EngineChoicePresentation

  @Test("each card keeps its shipped spec table English")
  func shippedEnglish() {
    func card(_ c: Presentation.Choice) -> [[UInt8]] {
      c.specs.flatMap { [String(localized: $0.label), $0.value.resolved] }.map { Array($0.utf8) }
    }
    let fast = [
      "Model", "Parakeet v3", "Download size", "483 MB", "Languages", "25 European languages",
      "Runs on", "Apple Neural Engine",
    ].map { Array($0.utf8) }
    let all = [
      "Model", "Whisper Large v3 Turbo", "Download size", "886 MB", "Languages", "99+ languages",
      "Runs on", "Apple GPU",
    ].map { Array($0.utf8) }
    #expect(card(Presentation.fast(parakeetModel: "Parakeet v3")) == fast)
    #expect(card(Presentation.allLanguages) == all)
  }

  @Test("model names stay verbatim; the default names the shipped Parakeet model")
  func modelNames() {
    #expect(Presentation.fast.model == "Parakeet Ultra")
    #expect(Presentation.allLanguages.model == "Whisper Large v3 Turbo")
    for choice in [Presentation.fast, Presentation.allLanguages] {
      guard case .verbatim(let model) = choice.specs.first?.value else {
        Issue.record("the Model row of \(choice.model) is not a verbatim product name")
        continue
      }
      #expect(model == choice.model)
    }
  }

  @Test("the Fast card names the Parakeet model the Mac presents", arguments: [
    "Parakeet v3", "Parakeet Ultra",
  ])
  func fastNamesThePresentedModel(model: String) {
    let fast = Presentation.fast(parakeetModel: model)
    #expect(fast.model == model)
    guard case .verbatim(let row) = fast.specs.first?.value else {
      Issue.record("the Model row is not a verbatim product name")
      return
    }
    #expect(row == model)
  }

  /// #3792: a model update that changes a download changes its manifest; the card must follow.
  /// Each size is read from the bundled delivery manifest, an independent source.
  @Test("each card's download size is its delivery manifest's total", arguments: [
    ("Parakeet Ultra", "parakeet-delivery-manifest.json", "632 MB"),
    ("Parakeet v3", "parakeet-v3-retired-manifest.json", "483 MB"),
  ])
  func fastDownloadSizeFollowsTheManifest(model: String, manifest: String, shown: String) throws {
    #expect(Presentation.fastDownloadBytes(parakeetModel: model) == (try Self.totalBytes(manifest)))
    let fast = Presentation.fast(parakeetModel: model)
    #expect(fast.specs[1].value.resolved == shown)
  }

  @Test("the All Languages download size is the Whisper manifest's total")
  func whisperDownloadSizeFollowsTheManifest() throws {
    #expect(Presentation.whisperDownloadBytes == (try Self.totalBytes("whisper-delivery-manifest.json")))
    #expect(Presentation.allLanguages.specs[1].value.resolved == "886 MB")
  }

  static func totalBytes(_ manifest: String) throws -> Int64 {
    let data = try Data(
      contentsOf: RepoRoot.sourceURL("Sources/EnviousWispr/Resources/\(manifest)"))
    let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    return try #require((object["totalBytes"] as? NSNumber)?.int64Value)
  }
}
