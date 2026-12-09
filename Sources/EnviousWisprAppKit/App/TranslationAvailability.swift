import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation
import Observation

/// Whether the selected AI Polish model can translate a Record and translate take (#5005 §3.5).
///
/// The one definition of the eligibility the Keybinds row shows and the hotkey service arms on
/// (§3.9). The take keeps its own per-take admission in `LLMPolishStep`, which knows the resolved
/// prompt family; this answer only decides whether the key is live now.
enum TranslationAvailability {
  /// What the selected Ollama model is known to be, from the cached model list.
  enum OllamaHosting: Equatable {
    /// Runs on Ollama's servers.
    case hosted
    /// Runs on this Mac.
    case local
    /// Not in the cached list (yet): read as not eligible, never guessed.
    case unknown
  }

  /// Claude, OpenAI and Gemini translate once a model is chosen (an empty model is a model
  /// selection failure, not a readiness one: a missing API key still reads eligible here). Ollama
  /// translates only with a model known to run on Ollama's servers whose prompt family is the cloud
  /// prompt (an S1-mini or EG-1 id never is), the same decision the take makes. Apple Intelligence,
  /// EG-1, EG-M, S1-mini and Off never translate.
  static func canTranslate(
    provider: LLMProvider, effectiveModel: String, ollamaHosting: OllamaHosting
  ) -> Bool {
    guard provider.supportsDictationTranslation else { return false }
    switch provider {
    case .claude, .openAI, .gemini:
      return !effectiveModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .ollama:
      guard ollamaHosting == .hosted else { return false }
      return DefaultPromptPlanner.family(
        for: .ollama, modelID: effectiveModel, ollamaIsRemote: true, egOneFamily: .egOneFixed)
        == .cloudFixed
    case .appleIntelligence, .egOne, .egM, .s1Mini, .none:
      return false
    }
  }

  /// The selected dictation model's answer, from live settings and the cached Ollama list.
  @MainActor
  static func canTranslate(settings: SettingsManager, ollama: OllamaSetupService) -> Bool {
    canTranslate(
      provider: settings.llmProvider, effectiveModel: settings.effectiveLLMModel,
      ollamaHosting: ollamaHosting(of: settings.ollamaModel, in: ollama))
  }

  /// `model`'s hosting as the cached Ollama list knows it, by canonical name.
  @MainActor
  static func ollamaHosting(of model: String, in ollama: OllamaSetupService) -> OllamaHosting {
    let canonical = OllamaSetupService.canonicalModelName(model)
    guard let entry = ollama.downloadedModels.first(where: { $0.canonicalName == canonical })
    else { return .unknown }
    return entry.facts.isRemote ? .hosted : .local
  }
}

/// The app-lifetime Record and translate eligibility (#5005 §3.9): computed here and nowhere else,
/// published to the hotkey service (through `DictationRuntime` and `HotkeyController`) and read by
/// the Keybinds row, so the greyed row and the inactive key are one decision.
///
/// Seeded from the cached model list when built, before the first hotkey registration; unknown
/// hosting starts false. Recomputed after a provider or model setting changes (the settings
/// fanout calls `settingChanged`) and after the Ollama model list commits (observed here, even
/// while setup stays `.ready`). When the selected Ollama model is not in the list it asks the
/// existing single-flight off-page refresh, on a settings change and on app activation. Never on
/// a keypress, and no polling loop.
@MainActor
@Observable
final class TranslateKeyEligibility {
  /// Whether the selected model can translate now.
  private(set) var isEligible: Bool

  @ObservationIgnored private let settings: SettingsManager
  @ObservationIgnored private let ollama: OllamaSetupService
  @ObservationIgnored private let requestOllamaRefresh: @MainActor () -> Void
  @ObservationIgnored private var observing = false
  /// Told every actual change, after `isEligible` moved. One subscriber: the hotkey wiring.
  @ObservationIgnored var onChange: (@MainActor (Bool) -> Void)?

  init(
    settings: SettingsManager, ollama: OllamaSetupService,
    requestOllamaRefresh: @escaping @MainActor () -> Void
  ) {
    self.settings = settings
    self.ollama = ollama
    self.requestOllamaRefresh = requestOllamaRefresh
    isEligible = TranslationAvailability.canTranslate(settings: settings, ollama: ollama)
  }

  /// Starts watching the Ollama model list. Idempotent.
  func start() {
    guard !observing else { return }
    observing = true
    observeOllamaModels()
  }

  /// The settings fanout: a provider or model change recomputes now, after the settings sync has
  /// applied it (it may mirror the cloud model field into the Ollama one).
  func settingChanged(_ key: SettingsManager.SettingKey) {
    switch key {
    case .llmProvider, .llmModel, .ollamaModel:
      recompute()
      requestRefreshIfUnresolved()
    default:
      return
    }
  }

  /// App activation: an Ollama model the cached list does not know is asked about once.
  func applicationDidBecomeActive() {
    requestRefreshIfUnresolved()
  }

  /// Re-reads the inputs and publishes an actual change.
  func recompute() {
    let eligible = TranslationAvailability.canTranslate(settings: settings, ollama: ollama)
    guard eligible != isEligible else { return }
    isEligible = eligible
    onChange?(eligible)
  }

  private func requestRefreshIfUnresolved() {
    guard settings.llmProvider == .ollama,
      TranslationAvailability.ollamaHosting(of: settings.ollamaModel, in: ollama) == .unknown
    else { return }
    requestOllamaRefresh()
  }

  private func observeOllamaModels() {
    withObservationTracking {
      _ = ollama.downloadedModels
    } onChange: { [weak self] in
      // Fired before the new list is stored: read it on the next main turn, then rearm.
      Task { @MainActor [weak self] in
        guard let self, self.observing else { return }
        self.recompute()
        self.observeOllamaModels()
      }
    }
  }
}

extension TranslateKeyEligibility {
  /// The settings fanout's step for the dictation model (#5005 §3.9), in the plan's order: the
  /// setup monitors first, then eligibility. A provider or model change makes the dictation monitor
  /// cancel the shared off-page Ollama refresh, as a question about the previous model. The
  /// eligibility asks that same refresh about a hosted model the cached list does not know, so it
  /// must ask after the cancel; asked before, its probe is cancelled unrun and the key stays greyed.
  static func settingChanged(
    _ key: SettingsManager.SettingKey, monitors: PolishSetupMonitorHolder,
    eligibility: TranslateKeyEligibility?
  ) {
    monitors.settingChanged(key)
    eligibility?.settingChanged(key)
  }
}
