import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// Unit tests for `BackendMetadata` (PR7 of epic #763). Covers the three
/// display surfaces exposed to views/AppDelegate: `modelLabel`,
/// `llmLabel`, and `statusText(for:)`. Behavior parity with pre-PR7
/// the former root state getters is the contract.
@MainActor
@Suite("BackendMetadata")
struct BackendMetadataTests {

  // MARK: - modelLabel

  @Test("modelLabel: Parakeet backend names the presented Parakeet model", arguments: [
    "Parakeet v3", "Parakeet Ultra",
  ])
  func modelLabelParakeet(model: String) {
    let bm = makeBackendMetadata(parakeetModel: model)
    bm.settings.selectedBackend = .parakeet
    #expect(bm.modelLabel == model)
  }

  @Test("modelLabel: Whisper backend returns 'Whisper'")
  func modelLabelWhisper() {
    let bm = makeBackendMetadata()
    bm.settings.selectedBackend = .whisper
    #expect(bm.modelLabel == "Whisper")
  }

  // MARK: - llmLabel

  @Test("llmLabel: provider .none returns 'LLM Deactivated'")
  func llmLabelDeactivated() {
    let bm = makeBackendMetadata()
    bm.settings.llmProvider = .none
    #expect(bm.llmLabel == "LLM Deactivated")
  }

  @Test("llmLabel: empty model returns provider displayName")
  func llmLabelEmptyModelFallsBackToProviderName() {
    let bm = makeBackendMetadata()
    bm.settings.llmProvider = .openAI
    bm.settings.llmModel = ""
    #expect(bm.llmLabel == "OpenAI")
  }

  @Test(
    "llmLabel: a fixed-model engine shows its name, never its model id",
    arguments: [
      (LLMProvider.appleIntelligence, "apple-intelligence", "Apple Intelligence"),
      (LLMProvider.egOne, "eg-1", "EG-1"),
      (LLMProvider.s1Mini, "s1-mini", "S1-mini"),
    ])
  func llmLabelFixedModelEngineShowsItsName(
    provider: LLMProvider, storedModel: String, expected: String
  ) {
    let bm = makeBackendMetadata()
    bm.settings.llmProvider = provider
    bm.settings.llmModel = storedModel
    bm.llmDiscovery.discoveredModels = []
    #expect(bm.llmLabel == expected)
  }

  @Test("llmLabel: an unlisted cloud model still reads as a name (#5407)")
  func llmLabelUnlistedModelReadsAsAName() {
    let bm = makeBackendMetadata()
    bm.settings.llmProvider = .gemini
    bm.settings.llmModel = "gemini-future-model"
    bm.llmDiscovery.discoveredModels = []
    #expect(bm.llmLabel == "Gemini Future Model")
  }

  @Test("llmLabel: a name saved by discovery never replaces the clean name (#5407)")
  func llmLabelIgnoresDiscoveredName() {
    let bm = makeBackendMetadata()
    bm.settings.llmProvider = .openAI
    bm.settings.llmModel = "gpt-4o-mini"
    bm.llmDiscovery.discoveredModels = [
      LLMModelInfo(
        id: "gpt-4o-mini",
        displayName: "Gpt 4o Mini",
        provider: .openAI,
        availability: .available,
        isRemote: false)
    ]
    #expect(bm.llmLabel == "GPT-4o mini")
  }

  @Test("llmLabel: Ollama provider reads ollamaModel, not llmModel")
  func llmLabelOllamaReadsOllamaModel() {
    let bm = makeBackendMetadata()
    bm.settings.llmProvider = .ollama
    bm.settings.ollamaModel = "llama3.2"
    bm.llmDiscovery.discoveredModels = []
    #expect(bm.llmLabel == "llama3.2")
  }

  // MARK: - polishLabel

  @Test("polishLabel: provider .none returns 'Off' even with stale model fields populated")
  func polishLabelOffIgnoresStaleModels() {
    let bm = makeBackendMetadata()
    bm.settings.llmProvider = LLMProvider.none
    bm.settings.llmModel = "gpt-4o-mini"
    bm.settings.ollamaModel = "llama3.2"
    #expect(bm.polishLabel == "Off")
  }

  @Test("polishLabel: a name saved by discovery never replaces the clean name (#5407)")
  func polishLabelIgnoresDiscoveredName() {
    let bm = makeBackendMetadata()
    bm.settings.llmProvider = .openAI
    bm.settings.llmModel = "gpt-4o-mini"
    bm.llmDiscovery.discoveredModels = [
      LLMModelInfo(
        id: "gpt-4o-mini",
        displayName: "Gpt 4o Mini",
        provider: .openAI,
        availability: .available,
        isRemote: false)
    ]
    #expect(bm.polishLabel == "GPT-4o mini")
  }

  @Test("polishLabel: a cloud model before discovery has its clean name (#5407)")
  func polishLabelPreDiscoveryHasCleanName() {
    let bm = makeBackendMetadata()
    bm.settings.llmProvider = .gemini
    bm.settings.llmModel = "gemini-2.0-flash"
    bm.llmDiscovery.discoveredModels = []
    #expect(bm.polishLabel == "Gemini 2.0 Flash")
  }

  /// #2649 (cloud review): the sidebar fell through to the raw model id and
  /// rendered `s1-mini`. The licence requires the exact spelling wherever the
  /// model is identified, so this row pins the surface, not only the constant.
  @Test("polishLabel: S1-mini is the licensed spelling, never the raw model id")
  func polishLabelS1MiniIsLicenceExact() {
    let bm = makeBackendMetadata()
    bm.settings.llmProvider = .s1Mini
    #expect(bm.settings.llmModel == "s1-mini", "the canonical id is lower-case; that is the trap")
    #expect(bm.polishLabel == "S1-mini")
    #expect(bm.polishLabel != "s1-mini")
  }

  @Test("polishLabel: Apple Intelligence is named directly, never the raw model id")
  func polishLabelAppleIntelligenceNamedDirectly() {
    let bm = makeBackendMetadata()
    bm.settings.llmProvider = .appleIntelligence
    bm.settings.llmModel = "apple-intelligence"
    bm.llmDiscovery.discoveredModels = []
    #expect(bm.polishLabel == "Apple Intelligence")
  }

  @Test("polishLabel: Ollama provider reads ollamaModel")
  func polishLabelOllamaReadsOllamaModel() {
    let bm = makeBackendMetadata()
    bm.settings.llmProvider = .ollama
    bm.settings.ollamaModel = "llama3.2"
    bm.llmDiscovery.discoveredModels = []
    #expect(bm.polishLabel == "llama3.2")
  }

  // MARK: - statusText(for:)

  /// #2065 replaced the per-engine cases here. There used to be a Parakeet block
  /// and a Whisper block, each pinning the active engine and
  /// asserting the same four strings — and only the Whisper block covered
  /// `.loadingModel`, which is precisely why the missing Parakeet case shipped.
  /// Two tables tested twice still leaves the untested cell untested.
  ///
  /// `statusText` no longer reads the engine at all, so an engine dimension here
  /// would assert a coupling the code does not have.
  nonisolated static let activeStates: [(PipelineState, String)] = [
    (.loadingModel, "Loading Model"),
    (.recording, "Recording"),
    (.transcribing, "Transcribing"),
    (.polishing, "Polishing"),
    (.error(.modelWedged), "Error"),
  ]

  @Test("statusText names every active phase, whichever engine is running", arguments: activeStates)
  func statusTextNamesActivePhases(state: PipelineState, expected: String) {
    let bm = makeBackendMetadata()
    #expect(bm.statusText(for: state) == expected)
  }

  /// The regression this issue was filed for. Against pre-fix `main` this case
  /// returns "Unloaded" — the engine-health label — while the model is loading.
  @Test("statusText: a loading model never reports the engine-health label")
  func loadingModelNeverReportsHealthLabel() {
    // Both health values, because the pre-fix bug rendered whichever one the
    // health closure happened to hold: "Unloaded" mid-load, or a flat "Loaded"
    // that is equally wrong while a load is in flight.
    for loaded in [true, false] {
      let bm = makeBackendMetadata(modelLoaded: loaded)
      let text = bm.statusText(for: .loadingModel)
      #expect(text == "Loading Model")
      #expect(text != "Unloaded")
      #expect(text != "Loaded")
    }
  }

  /// The two-way control for the fix: the states that SHOULD show engine health
  /// still do. Without this, deleting the health fallback entirely would pass
  /// the case above.
  @Test("statusText: idle, complete and advisory still report engine health")
  func restingStatesReportEngineHealth() {
    let unloaded = makeBackendMetadata(modelLoaded: false)
    #expect(unloaded.statusText(for: .idle) == "Unloaded")
    #expect(unloaded.statusText(for: .complete) == "Unloaded")

    let loaded = makeBackendMetadata(modelLoaded: true)
    #expect(loaded.statusText(for: .idle) == "Loaded")
  }

  /// #1891, pinned so the #2065 collapse cannot quietly take it with it: an
  /// advisory is NOT an error in the sidebar. The microphone sent nothing; the
  /// engine is fine, so the health label is the honest answer.
  @Test("statusText: advisory keeps falling through to health, never 'Error'")
  func advisoryIsNotAnError() {
    let bm = makeBackendMetadata(modelLoaded: true)
    #expect(bm.statusText(for: .advisory(.noTransport)) == "Loaded")
    #expect(bm.statusText(for: .advisory(.noTransport)) != "Error")
  }

  // MARK: - Fixture

  /// `modelLoaded` drives the engine-health label, which is what `.loadingModel`
  /// used to be mistaken for on the non-Whisper path (#2065).
  private func makeBackendMetadata(
    modelLoaded: Bool = false, parakeetModel: String = "Parakeet v3"
  ) -> BackendMetadata {
    let settings = SettingsManager()
    let llmDiscovery = LLMModelDiscoveryCoordinator(keychainManager: KeychainManager(), discoverModels: { _, _ in [] })
    return BackendMetadata(
      settings: settings,
      llmDiscovery: llmDiscovery, cloudModelList: { nil },
      activeModelLoaded: { modelLoaded },
      parakeetModelLabel: { parakeetModel }
    )
  }
}

/// #5414: language detection is a per-engine capability in the import freeze.
@Suite("FileImportSettingsFreeze engine switch", .tags(.productOutcome))
@MainActor
struct FileImportFreezeEngineSwitchTests {
  @Test("only Whisper reports a detected language")
  func detection() {
    #expect(FileImportSettingsFreeze.supportsLanguageDetection(.whisper))
    #expect(!FileImportSettingsFreeze.supportsLanguageDetection(.parakeet))
  }
}
