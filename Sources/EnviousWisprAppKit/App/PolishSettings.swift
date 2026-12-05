import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices

/// One surface's polish provider and models, read and written: the AI Polish screen (both
/// surfaces) and the dev control door call this, so seeding, overriding and following have
/// one owner (#2772 chunk 3 policy; moved out of `ProviderSetup` by #3765 PR-C).
@MainActor
enum PolishSettings {
  static func provider(on surface: ProviderSetupSurface, in settings: SettingsManager)
    -> LLMProvider
  {
    switch surface {
    case .dictation: return settings.llmProvider
    case .fileImport: return settings.effectiveFileImportLLMProvider
    // #4287: no engine until migrated or chosen; never dictation's.
    case .meetingSummary: return settings.effectiveMeetingSummaryLLMProvider
    }
  }

  /// #4911: whether any surface's saved choice is this local polish model now. Remove Model
  /// asks it before deleting files, so a model the user picked again for Transcribe a File or
  /// meeting summaries is kept, not only one dictation uses. Saved choices only: work in flight
  /// is the pin's question (`isPinnedInFlight`). A summary choice that summaries refuse
  /// (S1-mini, `MeetingSummary.capability`) selects nothing.
  static func selectsLocalPolishModel(_ model: LocalPolishModelID, in settings: SettingsManager)
    -> Bool
  {
    ProviderSetupSurface.allCases.contains { surface in
      let chosen = provider(on: surface, in: settings)
      if surface == .meetingSummary,
        MeetingSummary.capability(chosen, model: "", ollamaModelIsRemote: nil)
          == .notForSummaries
      {
        return false
      }
      return settings.polishModelID(for: chosen) == model
    }
  }

  static func cloudModel(on surface: ProviderSetupSurface, in settings: SettingsManager)
    -> String
  {
    switch surface {
    case .dictation: return settings.llmModel
    case .fileImport:
      return settings.fileImportLLMProvider == nil
        ? settings.llmModel : settings.fileImportLLMModel
    case .meetingSummary: return settings.meetingSummaryLLMModel
    }
  }

  static func ollamaModel(on surface: ProviderSetupSurface, in settings: SettingsManager)
    -> String
  {
    switch surface {
    case .dictation: return settings.ollamaModel
    case .fileImport:
      return settings.fileImportLLMProvider == nil
        ? settings.ollamaModel : settings.fileImportOllamaModel
    case .meetingSummary: return settings.meetingSummaryOllamaModel
    }
  }

  /// Writing the provider. An import write becomes an OVERRIDE, seeded first, per chunk 2:
  /// a pick that equals dictation's engine is still a pick.
  static func setProvider(
    _ newValue: LLMProvider, on surface: ProviderSetupSurface, in settings: SettingsManager
  ) {
    switch surface {
    case .dictation: settings.llmProvider = newValue
    case .fileImport:
      settings.seedFileImportPolishModelsIfNeeded(for: newValue)
      settings.fileImportLLMProvider = newValue
    // #4287: the summary surface owns its fields from migration on; nothing to seed.
    case .meetingSummary: settings.meetingSummaryLLMProvider = newValue
    }
  }

  /// Writing the cloud model. On the import surface this also creates the override, because
  /// editing the MODEL is choosing just as much as editing the provider is.
  static func setCloudModel(
    _ newValue: String, on surface: ProviderSetupSurface, in settings: SettingsManager
  ) {
    switch surface {
    case .dictation: settings.llmModel = newValue
    case .fileImport:
      settings.seedFileImportPolishModelsIfNeeded(for: settings.effectiveFileImportLLMProvider)
      if settings.fileImportLLMProvider == nil {
        settings.fileImportLLMProvider = settings.llmProvider
      }
      settings.fileImportLLMModel = newValue
    case .meetingSummary: settings.meetingSummaryLLMModel = newValue
    }
  }
}
