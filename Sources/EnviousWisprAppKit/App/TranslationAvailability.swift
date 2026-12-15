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
/// existing single-flight off-page refresh at start, on a settings change and on app activation. If
/// Ollama has not answered yet, a follow-up keeps asking its server for the model list until the
/// first answer (the user may start Ollama later and never bring this app forward). Never on a
/// keypress.
@MainActor
@Observable
final class TranslateKeyEligibility {
  /// Whether the selected model can translate now.
  private(set) var isEligible: Bool

  @ObservationIgnored private let settings: SettingsManager
  @ObservationIgnored private let ollama: OllamaSetupService
  @ObservationIgnored private let requestOllamaRefresh: @MainActor () -> Void
  @ObservationIgnored private var observing = false
  @ObservationIgnored private let sleep: @Sendable (Duration) async -> Void
  @ObservationIgnored private var followUp: Task<Void, Never>?
  /// A follow-up asks this many times at the short interval (about 30 seconds in all, enough for a
  /// server starting at login), then at the long one for as long as Ollama does not answer.
  static let followUpFastAsks = 10
  static let followUpInterval: Duration = .seconds(3)
  static let followUpSlowInterval: Duration = .seconds(30)
  /// Told every actual change, after `isEligible` moved. One subscriber: the hotkey wiring.
  @ObservationIgnored var onChange: (@MainActor (Bool) -> Void)?

  init(
    settings: SettingsManager, ollama: OllamaSetupService,
    requestOllamaRefresh: @escaping @MainActor () -> Void,
    sleep: @escaping @Sendable (Duration) async -> Void = {
      try? await Task.sleep(for: $0, tolerance: $0 / 10)
    }
  ) {
    self.settings = settings
    self.ollama = ollama
    self.requestOllamaRefresh = requestOllamaRefresh
    self.sleep = sleep
    isEligible = TranslationAvailability.canTranslate(settings: settings, ollama: ollama)
  }

  /// Starts watching the Ollama model list, and asks about a selected model the cached list does not
  /// know (EnviousWispr and Ollama both start at login, and Ollama's server may not answer yet).
  /// Idempotent.
  func start() {
    guard !observing else { return }
    observing = true
    observeOllamaModels()
    requestRefreshIfUnresolved()
    renewFollowUp()
  }

  /// Replaces the follow-up: the selection changed, so the short interval starts again. Waits before
  /// its first ask, because the caller has just asked the off-page refresh. One follow-up at a time;
  /// none when the selected model is already known.
  @discardableResult
  func renewFollowUp() -> Task<Void, Never>? {
    followUp?.cancel()
    followUp = nil
    guard isUnresolved else { return nil }
    let task = Task { [weak self, sleep] in
      var asks = 0
      repeat {
        await sleep(asks < Self.followUpFastAsks ? Self.followUpInterval : Self.followUpSlowInterval)
        asks += 1
      } while await self?.askAgain() ?? false
    }
    followUp = task
    return task
  }

  /// One follow-up ask. Returns whether to ask again: not once the model is known or deselected, and
  /// not once Ollama has answered, even when its list lacks the model (asking on would never end for
  /// a model the user does not have).
  ///
  /// Reads only the model list. The full detection behind `requestOllamaRefresh` can run
  /// `/usr/bin/which` on the main thread, and misses a running server that has no CLI link.
  private func askAgain() async -> Bool {
    guard !Task.isCancelled, isUnresolved else { return false }
    let answered = await ollama.refreshDownloadedModels()
    guard !Task.isCancelled else { return false }
    // The setup state still says Ollama is not running: bring it up to date once.
    if answered { requestOllamaRefresh() }
    return !answered
  }

  /// The settings fanout: a provider or model change recomputes now, after the settings sync has
  /// applied it (it may mirror the cloud model field into the Ollama one).
  func settingChanged(_ key: SettingsManager.SettingKey) {
    switch key {
    case .llmProvider, .llmModel, .ollamaModel:
      recompute()
      requestRefreshIfUnresolved()
      renewFollowUp()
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

  private var isUnresolved: Bool {
    settings.llmProvider == .ollama
      && !settings.ollamaModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && TranslationAvailability.ollamaHosting(of: settings.ollamaModel, in: ollama) == .unknown
  }

  private func requestRefreshIfUnresolved() {
    guard isUnresolved else { return }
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
