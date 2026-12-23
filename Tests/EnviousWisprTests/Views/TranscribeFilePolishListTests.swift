import EnviousWisprCore
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// The AI polish page of Transcribe a File (#5613). When this fails a customer cannot find an
/// engine in the list, or Cancel leaves the file on an engine they only looked at.
@MainActor
@Suite("Transcribe a File AI polish list", .tags(.productOutcome))
struct TranscribeFilePolishListTests {

  @Test("every engine on offer has one row, and one that is only in use gets its own")
  func oneRowPerEngine() {
    #expect(
      TranscribeFilePolishSection.onThisMac.providers(inUse: [.egOne])
        == [.egOne, .appleIntelligence])
    // Its models can run on Ollama's servers, so it is never under "On this Mac".
    #expect(TranscribeFilePolishSection.yourOwnSetup.providers(inUse: [.egOne]) == [.ollama])
    #expect(
      TranscribeFilePolishSection.cloud.providers(inUse: [.egOne]) == [.openAI, .gemini, .claude])
    #expect(TranscribeFilePolishSection.off.providers(inUse: [.egOne]) == [.none])
    // Dictation can be on S1-mini and the import follow it: that row shows, and EG-1 can still
    // be chosen.
    for provider in LLMProvider.allCases {
      let rows = TranscribeFilePolishSection.allCases.flatMap { $0.providers(inUse: [provider]) }
      #expect(rows.filter { $0 == provider }.count == 1, "\(provider)")
      #expect(rows.filter { $0 == .egOne }.count == 1, "\(provider)")
    }
  }

  @Test("Cancel puts back the earlier choice", arguments: [nil, LLMProvider.openAI])
  func cancelRestores(earlier: LLMProvider?) {
    let settings = SettingsManager(defaults: TestDefaults.suite("polish-\(UUID())")!)
    settings.llmProvider = .egOne
    settings.fileImportLLMProvider = earlier
    let opened = settings.fileImportPolishChoice
    PolishSettings.setProvider(.claude, on: .fileImport, in: settings)

    // Use writes nothing more, so the new pick is what stays.
    #expect(settings.fileImportLLMProvider == .claude)

    settings.restoreFileImportPolish(opened)
    #expect(settings.fileImportLLMProvider == earlier)
    #expect(settings.effectiveFileImportLLMProvider == earlier ?? .egOne)
    #expect(settings.llmProvider == .egOne)
  }

  /// The model is a choice of its own: with the engine unchanged, only the model can be wrong.
  @Test("Cancel puts back the cloud model, with and without another engine in between")
  func cancelRestoresTheCloudModel() {
    for visitsAnotherEngine in [false, true] {
      let settings = SettingsManager(defaults: TestDefaults.suite("polish-\(UUID())")!)
      PolishSettings.setProvider(.openAI, on: .fileImport, in: settings)
      PolishSettings.setCloudModel("gpt-earlier", on: .fileImport, in: settings)
      let opened = settings.fileImportPolishChoice

      PolishSettings.setCloudModel("gpt-cancelled", on: .fileImport, in: settings)
      if visitsAnotherEngine {
        PolishSettings.setProvider(.claude, on: .fileImport, in: settings)
        PolishSettings.setCloudModel("claude-cancelled", on: .fileImport, in: settings)
      }
      #expect(settings.effectiveFileImportLLMModel != "gpt-earlier")

      settings.restoreFileImportPolish(opened)
      #expect(settings.effectiveFileImportLLMProvider == .openAI)
      #expect(settings.effectiveFileImportLLMModel == "gpt-earlier")
      // A cancelled model does not come back with its engine later.
      PolishSettings.setProvider(.claude, on: .fileImport, in: settings)
      #expect(settings.effectiveFileImportLLMModel != "claude-cancelled")
      PolishSettings.setProvider(.openAI, on: .fileImport, in: settings)
      #expect(settings.effectiveFileImportLLMModel == "gpt-earlier")
    }
  }

  /// The settings sync copies the model field into Ollama's own, so the order of the writes counts.
  @Test("Cancel puts back the Ollama model", arguments: ["model-earlier", "", "model-stale"])
  func cancelRestoresTheOllamaModel(modelField: String) {
    let settings = SettingsManager(defaults: TestDefaults.suite("polish-\(UUID())")!)
    PolishSettings.setProvider(.ollama, on: .fileImport, in: settings)
    settings.fileImportLLMModel = modelField
    settings.fileImportOllamaModel = "model-earlier"
    settings.onChange = { [weak settings] key in
      guard let settings, key == .fileImportLLMModel,
        PipelineSettingsSync.shouldMirrorLLMModelToOllama(
          provider: settings.effectiveFileImportLLMProvider, llmModel: settings.fileImportLLMModel)
      else { return }
      settings.fileImportOllamaModel = settings.fileImportLLMModel
    }
    let opened = settings.fileImportPolishChoice

    PolishSettings.setCloudModel("model-cancelled", on: .fileImport, in: settings)
    #expect(settings.effectiveFileImportLLMModel == "model-cancelled")

    settings.restoreFileImportPolish(opened)
    #expect(settings.effectiveFileImportLLMModel == "model-earlier")
    #expect(settings.fileImportPolishChoice == opened)
  }

  /// It decides who pays for the next file.
  @Test("Cancel puts back the OpenAI account choice", arguments: OpenAIAuthMode.allCases)
  func cancelRestoresTheOpenAIAccount(earlier: OpenAIAuthMode) {
    let settings = SettingsManager(defaults: TestDefaults.suite("polish-\(UUID())")!)
    PolishSettings.setProvider(.openAI, on: .fileImport, in: settings)
    settings.openAIAuthMode = earlier
    let opened = settings.fileImportPolishChoice

    settings.openAIAuthMode = earlier == .apiKey ? .chatGPTPlan : .apiKey
    settings.restoreFileImportPolish(opened)
    #expect(settings.openAIAuthMode == earlier)
  }

  @Test("Cancel after a model change makes the import follow dictation again")
  func cancelRestoresFollowingAfterAModelChange() {
    let settings = SettingsManager(defaults: TestDefaults.suite("polish-\(UUID())")!)
    settings.llmProvider = .openAI
    settings.llmModel = "gpt-dictation"
    let opened = settings.fileImportPolishChoice
    PolishSettings.setCloudModel("gpt-cancelled", on: .fileImport, in: settings)

    settings.restoreFileImportPolish(opened)
    #expect(settings.fileImportLLMProvider == nil)
    #expect(settings.effectiveFileImportLLMModel == "gpt-dictation")
    #expect(settings.llmModel == "gpt-dictation")
    PolishSettings.setProvider(.openAI, on: .fileImport, in: settings)
    #expect(settings.effectiveFileImportLLMModel == "gpt-dictation")
  }

  @Test("Cancel reports what the put-back engine needs, then leaves")
  func cancelReportsThePutBackEngine() {
    let settings = SettingsManager(defaults: TestDefaults.suite("polish-\(UUID())")!)
    settings.fileImportLLMProvider = .appleIntelligence
    let opened = TranscribeFilePolishRestore(opened: settings.fileImportPolishChoice)
    PolishSettings.setProvider(.claude, on: .fileImport, in: settings)
    var steps: [String] = []
    opened.cancel(
      in: settings,
      readiness: {
        settings.effectiveFileImportLLMProvider == .claude ? .blocked(.needsSetup) : .ready
      },
      report: { steps.append($0 == .ready ? "ready" : "blocked") },
      leave: { steps.append("leave") })
    #expect(steps == ["ready", "leave"])
  }
}
