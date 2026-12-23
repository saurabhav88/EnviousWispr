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
    let opened = TranscribeFilePolishRestore(opened: settings.fileImportLLMProvider)
    PolishSettings.setProvider(.claude, on: .fileImport, in: settings)

    // Use writes nothing more, so the new pick is what stays.
    #expect(settings.fileImportLLMProvider == .claude)

    opened.restore(in: settings)
    #expect(settings.fileImportLLMProvider == earlier)
    #expect(settings.effectiveFileImportLLMProvider == earlier ?? .egOne)
    #expect(settings.llmProvider == .egOne)
  }

  @Test("Cancel reports what the put-back engine needs, then leaves")
  func cancelReportsThePutBackEngine() {
    let settings = SettingsManager(defaults: TestDefaults.suite("polish-\(UUID())")!)
    let opened = TranscribeFilePolishRestore(opened: .appleIntelligence)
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
