import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #2772 chunk 3 — the published discovery state must never describe a provider it is not
/// about.
///
/// **One coordinator now serves two screens.** Dictation's polisher and the file import's
/// can be different engines, so `discoveredModels` and `keyValidationState` acquired an
/// owner (`stateProvider`) and the Transcribe a File gate reads them only when that owner
/// matches. Three review rounds found three ways the label and the labelled could come
/// apart: a stale async completion publishing over a newer request, a request ENTRY moving
/// the owner while the previous catalog was still published, and an invalidated request
/// leaving a pending verdict nobody could ever resolve.
///
/// The last two are synchronous, so no generation counter reaches them. They are closed by
/// `stateProvider`'s `didSet` and by `invalidateInFlightDiscovery`, and these rows hold
/// those two invariants at the public paths that trigger them.
///
/// Product coverage: the failure a person sees is one engine's models listed under another
/// engine's name, or a Continue button stuck on "Checking that engine" forever.
@MainActor
@Suite("Discovery state attribution (#2772)", .tags(.productOutcome))
struct LLMDiscoveryAttributionTests {
  /// A model cache nobody else is writing to.
  ///
  /// The shared preference store on this machine already holds a real OpenAI catalog, so
  /// "loading OpenAI's cache leaves the list empty" would have been a claim about what
  /// happens to be on disk. Found by Codex, which also named the limit these rows do NOT
  /// reach: they drive the SYNCHRONOUS public transitions, never two overlapping async
  /// requests, so the late-completion half of the class rests on the guarded writers rather
  /// than on this suite.
  private static func coordinator() -> LLMModelDiscoveryCoordinator {
    let defaults = TestDefaults.suite(
      "ew.tests.discovery-attribution.\(UUID().uuidString)")!
    return LLMModelDiscoveryCoordinator(
      keychainManager: KeychainManager(), cacheDefaults: defaults, discoverModels: { _, _ in [] })
  }

  /// A settings store of its own, so a cache-load repair (#2884) can never touch the
  /// founder's real selection.
  private static func settings() -> SettingsManager {
    SettingsManager(
      defaults: TestDefaults.suite("ew.tests.discovery-attribution.settings.\(UUID().uuidString)")!)
  }

  private static func row(_ id: String, provider: LLMProvider) -> LLMModelInfo {
    LLMModelInfo(
      id: id, displayName: id, provider: provider, availability: .available, isRemote: false)
  }

  /// The owner change is the moment the old answers stop being true, and it is the ONLY
  /// moment: nothing else may need to remember to clear them.
  @Test("taking a new owner drops the previous owner's models and verdict")
  func aNewOwnerLabelsNothing() {
    let c = Self.coordinator()
    c.loadCachedModels(for: .gemini)
    c.discoveredModels = [Self.row("gemini-3-flash", provider: .gemini)]
    c.keyValidationState = .valid

    c.loadCachedModels(for: .openAI)

    #expect(c.stateProvider == .openAI)
    #expect(c.discoveredModels.isEmpty, "Gemini's catalog is sitting under OpenAI's name")
    #expect(
      c.keyValidationState == .idle,
      "Gemini's key verdict is being read as OpenAI's")
  }

  /// The other direction, so a rule that cleared on EVERY load would fail here. A refresh of
  /// the same provider must leave what is on screen alone.
  @Test("re-loading the same owner keeps a verdict it already reached")
  func aSameProviderReloadKeepsItsVerdict() {
    let c = Self.coordinator()
    c.loadCachedModels(for: .openAI)
    c.keyValidationState = .valid

    c.loadCachedModels(for: .openAI)

    #expect(c.keyValidationState == .valid, "a completed verdict was discarded by a refresh")
  }

  /// A pending verdict belongs to a request. Dismiss the request and the verdict has no
  /// author left, so leaving it standing means the gate says "Checking that engine" with
  /// nothing in flight that could ever finish.
  @Test("dismissing a request in flight also drops the verdict it was going to reach")
  func aDismissedRequestLeavesNoPendingVerdict() {
    let c = Self.coordinator()
    c.loadCachedModels(for: .openAI)
    c.keyValidationState = .validating
    c.isDiscoveringModels = true

    // Same provider, so the owner does NOT change: this is the case a rule keyed on the
    // owner alone cannot see.
    c.loadCachedModels(for: .openAI)

    #expect(c.keyValidationState == .idle, "the gate is stuck on Checking with nothing running")
    #expect(!c.isDiscoveringModels, "the spinner outlived the request that raised it")
  }

  @Test("reset leaves no owner and nothing labelled")
  func resetClearsEverything() {
    let c = Self.coordinator()
    c.loadCachedModels(for: .claude)
    c.discoveredModels = [Self.row("claude-haiku-4-5", provider: .claude)]
    c.keyValidationState = .validating
    c.isDiscoveringModels = true

    c.reset()

    #expect(c.stateProvider == nil)
    #expect(c.discoveredModels.isEmpty)
    #expect(c.keyValidationState == .idle)
    #expect(!c.isDiscoveringModels)
  }
}

/// #2884: a catalog cached before "transcribe"/"audio" joined `excludePatterns` still holds
/// the dead id, and a plain Settings open reaches only the cache path. When this fails, the
/// user sees `gemini-3.5-transcribe` in the picker after upgrading, and a polish armed on it
/// keeps returning 400 until they re-save the key.
@MainActor
@Suite("Cached catalog pruning and repair (#2884)", .tags(.productOutcome))
struct LLMDiscoveryCachePruneTests {
  private static func fixture(discovered: [LLMModelInfo] = []) -> (
    LLMModelDiscoveryCoordinator, UserDefaults, SettingsManager
  ) {
    let cache = TestDefaults.suite("ew.tests.2884.cache.\(UUID().uuidString)")!
    let settings = SettingsManager(
      defaults: TestDefaults.suite("ew.tests.2884.settings.\(UUID().uuidString)")!)
    return (
      LLMModelDiscoveryCoordinator(keychainManager: KeychainManager(), cacheDefaults: cache, discoverModels: { _, _ in discovered }),
      cache, settings
    )
  }

  private static func cache(_ ids: [String], provider: LLMProvider, in defaults: UserDefaults) {
    let rows = ids.map {
      LLMModelInfo(id: $0, displayName: $0, provider: provider, availability: .available, isRemote: false)
    }
    defaults.set(try! JSONEncoder().encode(rows), forKey: "cachedModels_\(provider.rawValue)")
  }

  private static func cachedIDs(_ provider: LLMProvider, in defaults: UserDefaults) -> [String] {
    guard let data = defaults.data(forKey: "cachedModels_\(provider.rawValue)"),
      let rows = try? JSONDecoder().decode([LLMModelInfo].self, from: data)
    else { return [] }
    return rows.map(\.id)
  }

  @Test("a stale Gemini cache loses its audio-input ids, on screen and on disk")
  func staleCacheIsPrunedAndRewritten() {
    let (c, cache, settings) = Self.fixture()
    Self.cache(
      ["gemini-3.7-flash", "gemini-3.5-transcribe", "gemini-2.5-flash-native-audio-preview"],
      provider: .gemini, in: cache)

    c.loadCachedModels(for: .gemini)

    #expect(c.discoveredModels.map(\.id) == ["gemini-3.7-flash"])
    #expect(Self.cachedIDs(.gemini, in: cache) == ["gemini-3.7-flash"])
  }

  /// #4353 decision 7: a leftover audio-input pick is not swapped; it gets the normal notice.
  @Test("a polish armed on the pruned id stays chosen")
  func armedDeadIDIsRepaired() {
    let (c, cache, settings) = Self.fixture()
    settings.llmProvider = .gemini
    settings.llmModel = "gemini-3.5-transcribe"
    Self.cache(["gemini-3.5-transcribe", "gemini-3.7-flash"], provider: .gemini, in: cache)

    c.loadCachedModels(for: .gemini)

    #expect(settings.llmModel == "gemini-3.5-transcribe")
    #expect(Self.cachedIDs(.gemini, in: cache) == ["gemini-3.7-flash"])
  }

  /// Both surfaces armed on the dead id share one cache. Dictation's pane opens first and
  /// prunes it; the import's pane then loads an already-clean cache and must still repair
  /// its own armed model.
  /// #4353 decision 7: neither surface's leftover audio-input pick is swapped.
  @Test("a second surface armed on the dead id stays chosen after an already-pruned cache")
  func secondSurfaceIsRepairedWithoutPruning() {
    let (c, cache, settings) = Self.fixture()
    settings.llmProvider = .gemini
    settings.llmModel = "gemini-3.5-transcribe"
    settings.fileImportLLMProvider = .gemini
    settings.fileImportLLMModel = "gemini-3.5-transcribe"
    Self.cache(["gemini-3.5-transcribe", "gemini-3.7-flash"], provider: .gemini, in: cache)

    c.loadCachedModels(for: .gemini)
    #expect(Self.cachedIDs(.gemini, in: cache) == ["gemini-3.7-flash"])
    #expect(settings.fileImportLLMModel == "gemini-3.5-transcribe", "the import was repaired by dictation's load")

    c.loadCachedModels(for: .gemini)
    #expect(settings.fileImportLLMModel == "gemini-3.5-transcribe")
  }

  /// #4353 D2: with no model chosen and nothing remembered, pruning a cloud cache fills nothing in.
  @Test("#4353 pruning a cloud cache never fills an empty choice")
  func pruningNeverFillsAnEmptyChoice() {
    let (c, cache, settings) = Self.fixture()
    settings.llmProvider = .gemini
    settings.llmModel = ""
    settings.fileImportLLMProvider = .gemini
    settings.fileImportLLMModel = ""
    Self.cache(["gemini-3.5-transcribe", "gemini-3.7-flash"], provider: .gemini, in: cache)

    c.loadCachedModels(for: .gemini)

    #expect(Self.cachedIDs(.gemini, in: cache) == ["gemini-3.7-flash"])
    #expect(settings.llmModel == "")
    #expect(settings.fileImportLLMModel == "")
  }

  @Test("a clean cache is left alone: no rewrite, no repair")
  func cleanCacheIsUntouched() {
    let (c, cache, settings) = Self.fixture()
    settings.llmProvider = .gemini
    settings.llmModel = "gemini-3.7-pro"
    Self.cache(["gemini-3.7-flash", "gemini-3.7-pro"], provider: .gemini, in: cache)
    let before = cache.data(forKey: "cachedModels_gemini")

    c.loadCachedModels(for: .gemini)

    #expect(c.discoveredModels.map(\.id) == ["gemini-3.7-flash", "gemini-3.7-pro"])
    #expect(cache.data(forKey: "cachedModels_gemini") == before, "a clean cache was rewritten")
    #expect(settings.llmModel == "gemini-3.7-pro")
  }

  /// #2884: a cached Ollama row carries no capability, so the first load drops the legacy
  /// cache once; a list discovery wrote first is already filtered and must survive.
  @Test("a legacy Ollama cache is dropped once, a fresh list survives", arguments: [false, true])
  func ollamaCacheUpgrade(discoverFirst: Bool) async {
    let fresh = LLMModelInfo(
      id: "qwen3:8b", displayName: "Qwen", provider: .ollama, availability: .available,
      isRemote: false)
    let (c, cache, settings) = Self.fixture(discovered: [fresh])
    Self.cache(["bge-m3:latest"], provider: .ollama, in: cache)
    if !discoverFirst {
      c.loadCachedModels(for: .ollama)
      #expect(c.discoveredModels.isEmpty)
      #expect(cache.data(forKey: "cachedModels_ollama") == nil)
    }
    await c.validateKeyAndDiscoverModels(provider: .ollama, settings: settings)
    c.loadCachedModels(for: .ollama)
    #expect(c.discoveredModels.map(\.id) == ["qwen3:8b"])
    #expect(Self.cachedIDs(.ollama, in: cache) == ["qwen3:8b"])
  }

  /// #3142: a cache written by an older build can hold an Apple Intelligence row whose status or
  /// language is stale. Loading the cache recomputes the row from the local availability check.
  @Test("an Apple Intelligence cache load replaces a stale cached row with a fresh one")
  func appleIntelligenceCacheLoadIsFresh() throws {
    let defaults = TestDefaults.suite(
      "ew.tests.discovery-attribution.ai.\(UUID().uuidString)")!
    let stale = LLMModelInfo(
      id: "apple-intelligence", displayName: "Stale label from an old cache",
      provider: .appleIntelligence, availability: .available, isRemote: false)
    defaults.set(try JSONEncoder().encode([stale]), forKey: "cachedModels_appleIntelligence")
    let c = LLMModelDiscoveryCoordinator(
      keychainManager: KeychainManager(), cacheDefaults: defaults, discoverModels: { _, _ in [] })

    let settings = SettingsManager(
      defaults: TestDefaults.suite("ew.tests.discovery-attribution.ai.settings.\(UUID().uuidString)")!)
    c.loadCachedModels(for: .appleIntelligence)

    #expect(c.discoveredModels.count == 1)
    #expect(c.discoveredModels.first?.appleIntelligenceStatus != nil)
    #expect(c.discoveredModels.first?.displayName != "Stale label from an old cache")
  }
}
