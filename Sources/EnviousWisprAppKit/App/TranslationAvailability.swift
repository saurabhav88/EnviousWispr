import AppKit
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation
import Observation
import os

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
/// existing single-flight off-page refresh, on a settings change, on app activation, and for a
/// short bounded while after the app starts or the Ollama app launches (its server needs a moment
/// to answer, and the user may never bring this app forward). Never on a keypress, and no
/// open-ended polling loop.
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
  @ObservationIgnored private var followUpGeneration = 0
  @ObservationIgnored private var launchObservation: NSKeyValueObservation?
  /// The Ollama app's bundle identifier; its launch starts a follow-up.
  nonisolated static let ollamaAppBundleID = "com.electron.ollama"
  /// How many times, and how far apart, a follow-up asks the refresh while the selected hosted
  /// model is still unknown: about 30 seconds in all, enough for the server to start.
  static let followUpAttempts = 10
  static let followUpInterval: Duration = .seconds(3)
  /// Told every actual change, after `isEligible` moved. One subscriber: the hotkey wiring.
  @ObservationIgnored var onChange: (@MainActor (Bool) -> Void)?

  init(
    settings: SettingsManager, ollama: OllamaSetupService,
    requestOllamaRefresh: @escaping @MainActor () -> Void,
    sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
  ) {
    self.settings = settings
    self.ollama = ollama
    self.requestOllamaRefresh = requestOllamaRefresh
    self.sleep = sleep
    isEligible = TranslationAvailability.canTranslate(settings: settings, ollama: ollama)
  }

  /// Starts watching the Ollama model list and the Ollama app's launch, and follows up on a
  /// selected hosted model the first check could not resolve (EnviousWispr and Ollama both start
  /// at login, and Ollama's server may not answer yet). Idempotent.
  func start() {
    guard !observing else { return }
    observing = true
    observeOllamaModels()
    observeOllamaLaunches()
    startFollowUp()
  }

  /// Starts the Ollama app launch watch. Called once, from `start()`.
  private func observeOllamaLaunches() {
    // Watches the running list itself, not `didLaunchApplicationNotification`: Ollama.app is
    // `LSUIElement`, and macOS sends that notification only for apps that appear in the Dock. A
    // new Ollama pid is a launch.
    @Sendable func ollamaPIDs() -> Set<pid_t> {
      Set(
        NSWorkspace.shared.runningApplications
          .filter { $0.bundleIdentifier == Self.ollamaAppBundleID }
          .map(\.processIdentifier))
    }
    let seen = OSAllocatedUnfairLock(initialState: ollamaPIDs())
    launchObservation = NSWorkspace.shared.observe(\.runningApplications) { [weak self] _, _ in
      let now = ollamaPIDs()
      let launched = seen.withLock { previous -> Bool in
        defer { previous = now }
        return !now.subtracting(previous).isEmpty
      }
      guard launched else { return }
      Task { @MainActor [weak self] in self?.ollamaAppLaunched() }
    }
  }

  /// The Ollama app launched: ask about an unresolved hosted model until its server answers. A
  /// launch during a running follow-up renews it, so the full window follows the launch.
  func ollamaAppLaunched() {
    followUp?.cancel()
    followUp = nil
    startFollowUp()
  }

  /// Asks the refresh up to `followUpAttempts` times while the selected hosted model is unknown;
  /// stops as soon as it is resolved or Ollama is no longer selected. One follow-up at a time.
  @discardableResult
  func startFollowUp() -> Task<Void, Never>? {
    guard followUp == nil, isUnresolved else { return nil }
    followUpGeneration += 1
    let generation = followUpGeneration
    let task = Task { [weak self] in
      for _ in 0..<Self.followUpAttempts {
        guard !Task.isCancelled, let self, self.isUnresolved else { break }
        self.requestOllamaRefresh()
        await self.sleep(Self.followUpInterval)
      }
      // A renewed follow-up owns the slot now; only the live one clears it.
      guard let self, self.followUpGeneration == generation else { return }
      self.followUp = nil
    }
    followUp = task
    return task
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

  private var isUnresolved: Bool {
    settings.llmProvider == .ollama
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
