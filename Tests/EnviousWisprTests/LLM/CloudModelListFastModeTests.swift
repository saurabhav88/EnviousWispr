import Foundation
import Testing

@testable import EnviousWisprLLM

/// #5393: the list's `fastMode` key. Kept out of `CloudModelListTests`, whose file is in the
/// fixed cloud PR test bundle (`Project.swift`).
@Suite("Cloud model list fast mode (#5393)", .tags(.productOutcome))
struct CloudModelListFastModeTests {
  private static let fixtures = RepoRoot.sourceURL("scripts/cloud-models/fixtures")

  @Test("fastMode is true only on a row that carries it")
  func fastMode() throws {
    let list = try CloudModelList.validated(
      from: Data(contentsOf: Self.fixtures.appending(path: "valid/fast-mode.json"))
    ).get()
    #expect(list.models.map(\.fastMode) == [true, true])
    let seed = try CloudModelList.validated(
      from: Data(contentsOf: RepoRoot.sourceURL("website/public/cloud-models-v2.json"))
    ).get()
    #expect(seed.models.contains { $0.provider == .gemini && $0.fastMode } == false)
  }
}
