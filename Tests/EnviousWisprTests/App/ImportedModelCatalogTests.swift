import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// Class: `.productOutcome`: when these fail, Transcribe again with hides a model the shared
/// list offers, lists one this Mac cannot run as ready, or offers Cohere on a Mac that has none.
@MainActor
@Suite("Imported model catalog (#5414)", .tags(.productOutcome), .timeLimit(.minutes(1)))
struct ImportedModelCatalogTests {

  private static func parakeet(_ model: ParakeetModel) -> ParakeetModelSelection {
    ParakeetModelSelection(
      model: model, revision: nil, directory: URL(fileURLWithPath: "/tmp/\(model.rawValue)"),
      cacheOnly: true, displayBytes: 1, repairable: false, generation: 0)
  }

  private static func catalog(
    cohereOffered: Bool, parakeets: [ParakeetModelSelection] = [],
    installed: [SpeechModelID: ImportedASRSelection] = [:]
  ) -> ImportedModelCatalog {
    ImportedModelCatalog(
      offers: SpeechModelTable.rows(cohereOffered: cohereOffered).map {
        .init(model: $0.model, title: $0.name)
      },
      parakeetSelections: { parakeets },
      fileSelection: { installed[$0] })
  }

  @Test("the four models are listed in the shared list's order; one not on this Mac is not ready")
  func fourRowsInListOrder() async {
    let catalog = Self.catalog(
      cohereOffered: true, installed: [.whisper: ImportedTranscriberRig.whisperChoice])
    #expect(catalog.choices.isEmpty, "nothing is read before refresh")
    await catalog.refresh()
    let order = SpeechModelTable.rows(cohereOffered: true).map(\.model)
    #expect(Set(order) == Set(SpeechModelID.allCases))
    #expect(catalog.choices.map(\.modelID) == order)
    #expect(
      catalog.choices.map(\.isInstalled) == order.map { $0 == .whisper },
      "Parakeet, Cohere Large and Cohere Small are listed, not ready")
    #expect(catalog.choices.allSatisfy { $0.isCurrent == false }, "the row owner marks current")
  }

  @Test("two installed Parakeet versions are both listed, in the order delivery gives them")
  func twoParakeetVersions() async {
    let catalog = Self.catalog(
      cohereOffered: true, parakeets: [Self.parakeet(.v3), Self.parakeet(.ultra)],
      installed: [.cohereSmall: ImportedTranscriberRig.cohereSmallChoice])
    await catalog.refresh()
    let ids = catalog.choices.map(\.id)
    #expect(ids.prefix(2) == ["parakeet.v3", "parakeet.ultra"])
    #expect(catalog.choices.prefix(2).allSatisfy { $0.modelID == .parakeet && $0.isInstalled })
    #expect(ids.count == 5, "two Parakeet rows plus the other three models")
    #expect(catalog.choices.first { $0.modelID == .cohereSmall }?.isInstalled == true)
  }

  @Test("a Mac below the Cohere floor offers no Cohere row")
  func macOS14OffersNoCohere() async {
    let catalog = Self.catalog(
      cohereOffered: false, installed: [.whisper: ImportedTranscriberRig.whisperChoice])
    await catalog.refresh()
    #expect(catalog.choices.map(\.modelID) == [.parakeet, .whisper])
    #expect(catalog.choices.contains { $0.modelID.family == .cohere } == false)
  }
}
