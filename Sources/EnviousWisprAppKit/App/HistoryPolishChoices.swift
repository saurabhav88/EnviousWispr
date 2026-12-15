import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprModelDelivery
import EnviousWisprServices

@MainActor
struct HistoryPolishChoices {
  let settings: SettingsManager
  let monitor: PolishSetupMonitorHolder
  let runtime: LocalPolishRuntimeSet
  let availability: AIAvailabilityCoordinator
  let setup: SetupCoordinator
  let discovery: LLMModelDiscoveryCoordinator
  let savedKeys: SavedKeyPresence
  let chatGPT: ChatGPTAccountStatus
  let ollamaRemoteness: @MainActor (String) -> Bool?
  var egmState: @MainActor () -> DeliveryState? = { nil }

  /// #2884: History offers only models the daemon says can generate; the inventory
  /// (Manage Models, Browse) keeps every installed model.
  static func ollamaChoiceNames(from models: [OllamaDownloadedModel]) -> [String] {
    models.filter(\.facts.isGenerationChoice).map(\.exactName)
  }

  func available(for surface: HistoryRepolishRunner.Surface) -> [HistoryPolishChoice] {
    let memory: CloudModelMemory
    let active: LLMProvider
    let currentModel: String
    switch surface {
    case .dictation:
      memory = settings.dictationCloudModelMemory
      active = settings.llmProvider
      currentModel = settings.effectiveLLMModel
    case .transcript:
      memory =
        settings.fileImportLLMProvider == nil
        ? settings.dictationCloudModelMemory : settings.fileImportCloudModelMemory
      active = settings.effectiveFileImportLLMProvider
      currentModel = settings.effectiveFileImportLLMModel
    case .summary:
      memory = settings.meetingSummaryCloudModelMemory
      active = settings.effectiveMeetingSummaryLLMProvider
      currentModel = settings.effectiveMeetingSummaryLLMModel
    }
    let size = settings.preferredEGOneSize
    return LLMProvider.allCases.flatMap { provider -> [HistoryPolishChoice] in
      guard provider != .none else { return [] }
      if provider == .egOne {
        guard surface != .summary else { return [] }
        let model = LLMProvider.egOneModelName
        return EGOneSize.allCases.compactMap { candidate in
          guard isReady(provider, model: model, surface: surface, size: candidate)
          else { return nil }
          return HistoryPolishChoice(provider: provider, model: model, egOneSize: candidate)
        }
      }
      if provider == .egM {
        guard surface == .summary,
          LLMProvider.isEGMSupported(physicalMemoryBytes: settings.physicalMemoryBytes),
          isReady(.egM, model: LLMProvider.egMModelName, surface: .summary, size: size)
        else { return [] }
        return [HistoryPolishChoice(provider: .egM, model: LLMProvider.egMModelName)]
      }
      let models: [String]
      if provider == .ollama {
        models = Self.ollamaChoiceNames(from: setup.ollamaSetup.downloadedModels)
      } else {
        let model =
          provider == active
          ? currentModel
          : LLMProvider.localModel(for: provider, ollamaModel: "") ?? memory.model(for: provider)
            ?? ""
        models = model.isEmpty ? [] : [model]
      }
      return models.compactMap { model in
        let remote = provider == .ollama ? ollamaRemoteness(model) : nil
        if surface == .summary,
          case .notForSummaries = MeetingSummary.capability(
            provider, model: model, ollamaModelIsRemote: remote,
            physicalMemoryBytes: settings.physicalMemoryBytes)
        {
          return nil
        }
        guard isReady(provider, model: model, surface: surface, size: size) else { return nil }
        return HistoryPolishChoice(
          provider: provider, model: model,
          sendsTextOffMac: TranscribeFileView.isCloud(provider, ollamaModelIsRemote: remote))
      }
    }
  }

  private func isReady(
    _ provider: LLMProvider, model: String, surface: HistoryRepolishRunner.Surface, size: EGOneSize
  ) -> Bool {
    // #5394: on "ChatGPT plan" the OpenAI key is not used, so its changes do not matter.
    let onPlan = provider == .openAI && chatGPT.planFact != nil
    guard onPlan || !savedKeys.hasPendingMutation(for: provider) else { return false }
    let facts = PolishSetupFacts.live(
      localPolishRuntimes: runtime, egOneSize: size, aiAvailability: availability, setup: setup,
      validationProvider: discovery.stateProvider, cloudValidation: discovery.keyValidationState,
      openAIKeySaved: savedKeys.savedFlag(for: .openAI),
      geminiKeySaved: savedKeys.savedFlag(for: .gemini),
      claudeKeySaved: savedKeys.savedFlag(for: .claude),
      savedKeyPresence: savedKeys, cloudVerdicts: discovery.cloudVerdicts,
      ollamaModel: provider == .ollama ? model : "",
      selectedCloudModel: PolishSetupMonitor.usesCloudKey(provider) ? model : nil,
      cloudModelEvidence: discovery.cloudModelObservations,
      chatGPTPlan: chatGPT.planFact,
      egmState: egmState())
    let gate = FileImportPolishGate.readiness(
      provider: provider, facts: facts, hasUnsavedKeyDraft: false)
    if surface == .transcript {
      return gate.isReady
        && (!PolishSetupMonitor.usesCloudKey(provider)
          || PolishSetupReadiness.cloudModelReadiness(provider, facts: facts) == .noProblem)
    }
    // Ollama can offer every installed model; the monitor's readiness only has the default.
    if provider == .ollama { return gate.isReady }
    if provider == .egOne {
      return PolishSetupReadiness.evaluate(provider: provider, facts: facts) == .noProblem
    }
    if surface == .dictation, let monitor = monitor.monitor {
      return monitor.readiness(for: provider) == .noProblem
    }
    if surface == .summary, let monitor = monitor.summaryMonitor {
      return monitor.readiness(for: provider) == .noProblem
    }
    return PolishSetupReadiness.evaluate(provider: provider, facts: facts) == .noProblem
  }
}
