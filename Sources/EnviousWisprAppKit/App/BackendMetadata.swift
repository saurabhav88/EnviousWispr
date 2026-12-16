import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Observation

/// PR7 of epic #763. Display-only labels for the active ASR backend, the
/// LLM polish provider/model, and the pipeline status string. Replaces
/// the former root state's `activeModelName`, `activeLLMDisplayName`, `modelStatusText`.
/// `statusText(for:)` takes the active `PipelineState` as a parameter to
/// keep `EnviousWisprPipeline` out of this home's import set.
@Observable @MainActor
final class BackendMetadata {
  let settings: SettingsManager
  let llmDiscovery: LLMModelDiscoveryCoordinator
  /// #4353 D6: the cloud model list the chosen model's label is resolved under.
  let cloudModelList: @MainActor () -> CloudModelList?
  /// Whether the ACTIVE engine's model is resident — the EngineCoordinator's
  /// published truth, injected as a closure. The manager's own flag stopped
  /// covering WhisperKit when #1386 made it Parakeet-only (cloud review P2:
  /// a warmed multilingual model rendered "Unloaded").
  let activeModelLoaded: @MainActor () -> Bool
  /// #3546: the Parakeet model this Mac presents (`ModelDeliveryHome.parakeetModelLabel`):
  /// "Parakeet v3" while v3 serves, "Parakeet Ultra" once Ultra does.
  let parakeetModelLabel: @MainActor () -> String

  /// #2065 dropped the `asrManager` collaborator: its only reader was the
  /// per-engine branch in `statusText(for:)`, so collapsing that left it
  /// assigned and never read.
  init(
    settings: SettingsManager,
    llmDiscovery: LLMModelDiscoveryCoordinator,
    cloudModelList: @escaping @MainActor () -> CloudModelList?,
    activeModelLoaded: @escaping @MainActor () -> Bool,
    parakeetModelLabel: @escaping @MainActor () -> String
  ) {
    self.settings = settings
    self.llmDiscovery = llmDiscovery
    self.cloudModelList = cloudModelList
    self.activeModelLoaded = activeModelLoaded
    self.parakeetModelLabel = parakeetModelLabel
  }

  var modelLabel: String {
    switch settings.selectedBackend {
    case .parakeet: parakeetModelLabel()
    case .whisper: "Whisper"
    case .cohere: settings.selectedSpeechModel.displayName
    }
  }

  /// Sidebar AI Polish row label. Reads the CONFIGURED polish target
  /// (a settings readout), not runtime availability or last-polish
  /// success — a configured-but-unreachable provider still shows its
  /// model name; per-dictation outcomes surface on the transcript.
  /// Apple Intelligence is named directly: its model id never varies
  /// and discovery only runs when the settings pane is visited. The fixed
  /// names are READ from `LLMProvider.displayName`, never restated here
  /// (#2650): this arm was one of four sites spelling the same string.
  var polishLabel: String {
    switch settings.llmProvider {
    case .none:
      String(
        localized: "Off",
        comment:
          "Short disabled-state label shared by AI polish, model unload policy, microphone readiness, Live Preview, and switches."
      )
    case .appleIntelligence: LLMProvider.appleIntelligence.displayName
    case .egOne: LLMProvider.egOne.displayName  // #1271: fixed name, like Apple Intelligence above
    // #2649 (cloud review): falling through to `llmLabel` rendered the model id
    // `s1-mini`, and the licence requires the exact spelling wherever the
    // model is identified. One owner for that string.
    case .s1Mini: LLMProvider.s1Mini.displayName
    case .egM: LLMProvider.egM.displayName
    // #2651: enumerated rather than `default:`. `llmLabel` renders
    // `settings.effectiveLLMModel`, which is the right answer only where the
    // user CHOOSES the model. A fixed-model engine reaching this arm would
    // show its internal id, which is the defect #1271 fixed for EG-1 and #2649
    // fixed again for S1-mini. The compiler now asks the question instead.
    case .openAI, .gemini, .claude, .ollama: llmLabel
    }
  }

  var llmLabel: String {
    guard settings.llmProvider != .none else {
      return String(
        localized: "LLM Deactivated", comment: "Sidebar and menu: no AI polish provider is chosen.")
    }
    switch settings.llmProvider {
    // #3142: a fixed-model engine has no model the user chooses, so its id ("apple-intelligence",
    // "eg-1") is never a label; the status menu showed it in every language. `polishLabel`
    // names these the same way.
    case .appleIntelligence, .egOne, .egM, .s1Mini: return settings.llmProvider.displayName
    case .none, .openAI, .gemini, .claude, .ollama: break
    }
    let model = settings.effectiveLLMModel  // #1173: single source of truth
    if model.isEmpty { return settings.llmProvider.displayName }
    return CloudModelPresentation.label(
      for: model, provider: settings.llmProvider, models: llmDiscovery.discoveredModels,
      list: cloudModelList())
  }

  /// #2065: ONE table, not one per engine. This branched on `activeBackendType`
  /// and the arms were identical apart from `.loadingModel`, which only the
  /// WhisperKit arm handled — so the sidebar called the fast engine "Unloaded"
  /// mid-load. Collapsed, not copied across: two hand-synchronised tables is
  /// what produced the bug. Exhaustive, so a new `PipelineState` fails to
  /// compile here rather than silently landing on the health label.
  func statusText(for state: PipelineState) -> String {
    switch state {
    case .loadingModel: return DictationNarrator.loadingModelSidebar
    case .recording: return DictationNarrator.recordingStatus
    case .transcribing: return DictationNarrator.shortCopy(for: .transcribing)
    case .polishing: return DictationNarrator.shortCopy(for: .polishing)
    case .error: return DictationNarrator.errorStatus
    // #1891: `.advisory` deliberately falls through to the engine-health label
    // ("Loaded" / "Unloaded") rather than showing "Error" in the sidebar. The
    // microphone sent nothing; the engine is fine. Kept distinct from `.error`
    // on purpose — do not collapse them.
    case .advisory, .idle, .complete:
      return activeModelLoaded()
        ? String(
          localized: "Loaded", comment: "Main window sidebar: the speech model is in memory.")
        : String(
          localized: "Unloaded", comment: "Main window sidebar: the speech model is not in memory.")
    }
  }
}
