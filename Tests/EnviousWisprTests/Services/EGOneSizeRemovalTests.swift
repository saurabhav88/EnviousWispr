import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import Foundation
import Observation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprLocalPolish
@testable import EnviousWisprModelDelivery
@testable import EnviousWisprServices

/// #4473 plan §3.1.1 S9. Bug class: removing an EG-1 size leaves the app on a size that is
/// gone (polish silently stops), moves a user who removed a size they do not use, or picks a
/// bigger model than the Mac was advised. Encounter: every press of a size card's Remove.
@Suite("Removing an EG-1 size moves the preference by one rule (#4473)", .tags(.productOutcome))
@MainActor
struct EGOneSizeRemovalTests {
  typealias Outcome = EGOneSizeRemoval.Outcome

  @Test("removing a size that is not the preference changes nothing")
  func anUnusedSizeChangesNothing() {
    for preference in EGOneSize.allCases {
      for removing in EGOneSize.allCases where removing != preference {
        for recommendation in EGOneSize.allCases {
          #expect(
            EGOneSizeRemoval.outcome(
              removing: removing, preference: preference, installed: Set(EGOneSize.allCases),
              recommendation: recommendation) == .preferenceUnchanged)
        }
      }
    }
  }

  @Test("the recommended size takes over when it is installed, and never the removed size")
  func theRecommendationTakesOver() {
    #expect(
      EGOneSizeRemoval.outcome(
        removing: .full, preference: .full, installed: [.full, .mini, .micro],
        recommendation: .micro) == .moveTo(.micro))
    // The removed size is still on disk and is the recommendation: it is not a candidate.
    #expect(
      EGOneSizeRemoval.outcome(
        removing: .mini, preference: .mini, installed: [.full, .mini, .micro],
        recommendation: .mini) == .moveTo(.micro))
  }

  @Test("without the recommendation the nearest installed size takes over, the smaller on a tie")
  func theNearestSizeTakesOver() {
    // Mini removed, full and Micro both one step away: the smaller one.
    #expect(
      EGOneSizeRemoval.outcome(
        removing: .mini, preference: .mini, installed: [.full, .micro, .mini],
        recommendation: .mini) == .moveTo(.micro))
    // Micro removed, recommendation not installed: Mini is nearer than full.
    #expect(
      EGOneSizeRemoval.outcome(
        removing: .micro, preference: .micro, installed: [.full, .mini],
        recommendation: .micro) == .moveTo(.mini))
    #expect(
      EGOneSizeRemoval.outcome(
        removing: .full, preference: .full, installed: [.full, .micro],
        recommendation: .mini) == .moveTo(.micro))
  }

  @Test("with no other size installed EG-1 is left and the preference returns to the recommendation")
  func theLastSizeLeavesEGOne() {
    for removing in EGOneSize.allCases {
      #expect(
        EGOneSizeRemoval.outcome(
          removing: removing, preference: removing, installed: [removing],
          recommendation: .mini) == .leaveEGOne(resetPreferenceTo: .mini))
    }
    // No stored preference reads as the full size.
    #expect(
      EGOneSizeRemoval.outcome(
        removing: .full, preference: nil, installed: [.full], recommendation: .micro)
        == .leaveEGOne(resetPreferenceTo: .micro))
  }

  @Test("applying an outcome writes only what the outcome names")
  func applyingAnOutcome() throws {
    func settings() -> SettingsManager {
      let name = "ew.eg1.removal.\(UUID().uuidString)"
      let defaults = TestDefaults.suite(name)!
      defaults.removePersistentDomain(forName: name)
      let s = SettingsManager(defaults: defaults)
      s.llmProvider = .egOne
      s.fileImportLLMProvider = .egOne
      s.meetingSummaryLLMProvider = .openAI
      s.selectEGOneSize(.full)
      return s
    }
    let unchanged = settings()
    EGOneSizeActions.apply(.preferenceUnchanged, to: unchanged)
    #expect(unchanged.egOneSize == .full && unchanged.llmProvider == .egOne)

    let moved = settings()
    EGOneSizeActions.apply(.moveTo(.micro), to: moved)
    #expect(moved.egOneSize == .micro)
    #expect(moved.llmProvider == .egOne && moved.fileImportLLMProvider == .egOne)

    let left = settings()
    var dictationSawReset = false
    left.onChange = { [unowned left] _ in
      if left.llmProvider == .egOne && left.egOneSize == .mini { dictationSawReset = true }
    }
    EGOneSizeActions.apply(.leaveEGOne(resetPreferenceTo: .mini), to: left)
    #expect(!dictationSawReset, "dictation left EG-1 after the reset, cancelling a Remove (#4911)")
    #expect(left.egOneSize == .mini)
    #expect(left.llmProvider == .appleIntelligence)
    #expect(left.fileImportLLMProvider == .appleIntelligence)
    #expect(left.meetingSummaryLLMProvider == .openAI)
  }

  // MARK: - While the removal runs (#5613)

  /// Mini really installed from tiny files in a temporary folder, chosen, with the real
  /// runtime and delivery behind its card. The other two sizes are not on this Mac.
  private struct Rig {
    let runtime: LocalPolishRuntime
    let delivery: EGOneDeliveryAdapter
    let actions: EGOneSizeActions
    let settings: SettingsManager
    let shard: URL
    let cleanup: () -> Void

    @MainActor func press() -> Task<Void, Never>? {
      actions.remove(.mini, settings: settings, recommendation: .mini)
    }

    /// Mini's card, gathered and marked the way the AI Polish page does it.
    @MainActor func card() throws -> EGOneSizeCard {
      let cards = EGOneSizeCardPresenter.cards(
        .init(
          preferred: settings.preferredEGOneSize, surfaceUsesEGOne: true,
          allowsRuntimeActivation: true, recommendation: .mini,
          installStates: Dictionary(
            uniqueKeysWithValues: EGOneSize.allCases.compactMap { size in
              actions.installState(size).map { (size, $0) }
            }),
          displayVersions: [:], downloadBytes: [:], facts: .none,
          physicalMemoryBytes: 16 << 30))
      return try #require(
        EGOneSizeCardPresenter.showingRemovals(cards, of: actions.removingSizes)
          .first { $0.size == .mini })
    }
  }

  private func rig() async throws -> Rig {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("eg1-removing-\(UUID().uuidString)", isDirectory: true)
    let install = root.appendingPathComponent("install", isDirectory: true)
    let metadata = root.appendingPathComponent("metadata", isDirectory: true)
    try FileManager.default.createDirectory(at: install, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
    let registration = try EGOneDeliveryAdapterMappingTests.shardedFixtureRegistration(
      install: install, metadata: metadata)
    let shard = install.appendingPathComponent("eg-1-00001-of-00002.gguf")
    try Data(count: 1000).write(to: shard)
    try Data(count: 2000).write(to: install.appendingPathComponent("eg-1-00002-of-00002.gguf"))
    let suite = "eg1-removing-\(UUID().uuidString)"
    let defaults = try #require(TestDefaults.suite(suite))
    let delivery = EGOneDeliveryAdapter(
      controller: ModelDeliveryController(defaults: try #require(TestDefaults.suite(suite))),
      registration: registration,
      version: nil, defaults: defaults)
    try #require(await delivery.adoptIfPresent(), "fixture model was not admitted")
    let coordinator = LocalPolishServerCoordinator()
    func runtime(_ size: EGOneSize, _ delivery: EGOneDeliveryAdapter?) -> LocalPolishRuntime {
      LocalPolishRuntime(
        manifest: nil, serverBinaryURL: nil, delivery: delivery,
        engine: TestLocalPolishEngine(), defaults: defaults, coordinator: coordinator,
        modelID: .egOne(size))
    }
    let mini = runtime(.mini, delivery)
    let set = LocalPolishRuntimeSet(
      egOne: runtime(.full, nil),
      s1Mini: LocalPolishExactModelTests.runtime(.s1Mini, defaults: defaults),
      additional: [mini, runtime(.micro, nil)])
    let settings = SettingsManager(defaults: defaults)
    settings.llmProvider = .egOne
    settings.selectEGOneSize(.mini)
    await Self.wait(for: mini) { if case .installed = $0 { true } else { false } }
    return Rig(
      runtime: mini, delivery: delivery, actions: EGOneSizeActions(runtimes: set),
      settings: settings, shard: shard,
      cleanup: {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
      })
  }

  /// Wakes on each published install state until `matches`; the suite's time limit bounds it.
  private static func wait(
    for runtime: LocalPolishRuntime, until matches: (EGOneInstallState) -> Bool
  ) async {
    while !matches(runtime.installState) {
      await withCheckedContinuation { continuation in
        withObservationTracking {
          _ = runtime.installState
        } onChange: {
          continuation.resume()
        }
      }
    }
  }

  @Test(
    "the press shows the size as being removed before the runtime answers, then not downloaded",
    .timeLimit(.minutes(1)))
  func thePressShowsRemovingAtOnce() async throws {
    let rig = try await rig()
    defer { rig.cleanup() }
    #expect(try rig.card().state == .installed)

    let removal = try #require(rig.press(), "the removal did not start")
    // No suspension since the press: the runtime has deleted nothing yet.
    let card = try rig.card()
    #expect(card.state == .removing)
    #expect(card.actions.isEmpty)
    #expect(!card.isSelected && !card.isInUse)
    #expect(FileManager.default.fileExists(atPath: rig.shard.path))

    await removal.value
    await Self.wait(for: rig.runtime) { $0 == .notInstalled }
    #expect(try rig.card().state == .notDownloaded)
    #expect(!FileManager.default.fileExists(atPath: rig.shard.path))
  }

  @Test(
    "a removal that waits and is then canceled shows the size as installed again",
    .timeLimit(.minutes(1)))
  func aCanceledRemovalShowsInstalledAgain() async throws {
    let rig = try await rig()
    defer { rig.cleanup() }
    rig.runtime.isPinnedInFlight = { true }
    #expect(rig.press() == nil, "a removal during a run must wait")
    #expect(try rig.card().state == .removing)

    rig.runtime.activateAndProbe()  // Choosing the size again.
    let card = try rig.card()
    #expect(card.state == .installed)
    #expect(card.actions.contains(.remove))
  }

  @Test(
    "a removal that fails with the files in place shows the size as installed again",
    .timeLimit(.minutes(1)))
  func aFailedRemovalShowsInstalledAgain() async throws {
    let rig = try await rig()
    defer { rig.cleanup() }
    rig.delivery.installLegacyUpgradeHooks(
      beforeEnsure: { true }, beforeDecline: { _ in false }, onAdmitted: {})
    let removal = try #require(rig.press(), "the removal did not start")
    #expect(try rig.card().state == .removing)

    await removal.value
    let card = try rig.card()
    #expect(card.state == .installed)
    #expect(card.actions.contains(.remove))
    #expect(FileManager.default.fileExists(atPath: rig.shard.path))
  }
}
