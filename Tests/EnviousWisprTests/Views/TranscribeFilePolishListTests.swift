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

  @Test("every engine on offer has one row, under the right heading")
  func oneRowPerEngine() {
    #expect(TranscribeFilePolishSection.onThisMac.providers == [.egOne, .appleIntelligence, .ollama])
    #expect(TranscribeFilePolishSection.cloud.providers == [.openAI, .gemini, .claude])
    #expect(TranscribeFilePolishSection.off.providers == [.none])
    let rows = TranscribeFilePolishSection.allCases.flatMap(\.providers)
    // S1-mini and EG-M have no row of their own; the EG-1 row stands for them.
    for provider in LLMProvider.allCases {
      let standing = TranscribeFilePolishSection.row(for: provider)
      #expect(rows.filter { $0 == standing }.count == 1, "\(provider)")
    }
    #expect(TranscribeFilePolishSection.row(for: .s1Mini) == .egOne)
    #expect(TranscribeFilePolishSection.row(for: .egM) == .egOne)
  }

  @Test("pressing the chosen row keeps its engine", arguments: [LLMProvider.s1Mini, .egM])
  func chosenRowKeepsItsEngine(dictation: LLMProvider) {
    let settings = SettingsManager(defaults: TestDefaults.suite("polish-\(UUID())")!)
    settings.llmProvider = dictation
    let pressed = TranscribeFilePolishSection.engine(
      pressing: .egOne, chosen: settings.effectiveFileImportLLMProvider)
    PolishSettings.setProvider(pressed, on: .fileImport, in: settings)
    #expect(settings.effectiveFileImportLLMProvider == dictation)
    // Any other row is a switch to the engine it names.
    #expect(TranscribeFilePolishSection.engine(pressing: .claude, chosen: dictation) == .claude)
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
