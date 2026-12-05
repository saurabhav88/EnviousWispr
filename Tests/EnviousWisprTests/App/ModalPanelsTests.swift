import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit

@MainActor
@Suite(.tags(.productOutcome), .serialized)
struct ModalPanelsTests {
  @Test("CustomWordsExportNotice.apply preserves prior error on .cancelled and clears on .exported")
  func customWordsExportNoticePreservedOnCancel() {
    var notice: CustomWordsExportNotice? = .failure("Earlier error")
    CustomWordsExportNotice.apply(.cancelled, to: &notice)
    #expect(notice == .failure("Earlier error"))

    CustomWordsExportNotice.apply(.nothingToExport, to: &notice)
    #expect(notice == CustomWordsExportNotice.forOutcome(.nothingToExport))

    CustomWordsExportNotice.apply(.exported, to: &notice)
    #expect(notice == nil)
  }

  @Test("SnippetsExportAction.applyMessage preserves prior error on .cancelled and clears on .written")
  func snippetsExportMessagePreservedOnCancel() {
    var message: String? = "Earlier failure"
    SnippetsExportAction.applyMessage(for: .cancelled, to: &message)
    #expect(message == "Earlier failure")

    SnippetsExportAction.applyMessage(for: .refusedLiveStore, to: &message)
    #expect(message == SnippetsExportAction.message(for: .refusedLiveStore))

    SnippetsExportAction.applyMessage(
      for: .written(URL(fileURLWithPath: "/tmp/out.json"), count: 1), to: &message)
    #expect(message == nil)
  }

  @Test("TranscribeFileExport.save refuses without evaluating text when eligibility is false")
  func transcribeFileSaveSkipsTextWhenIneligible() async {
    var evaluatedText = false
    let outcome = await TranscribeFileExport.save(
      suggestedName: "Sample",
      isEligible: { false },
      text: {
        evaluatedText = true
        return "Hello"
      }
    )
    #expect(outcome == nil)
    #expect(evaluatedText == false)
  }

  @Test("CustomWordsExportPanel.chooseDestination returns nil immediately when formats is empty")
  func customWordsPanelEmptyFormatsReturnsNil() async {
    let selection = await CustomWordsExportPanel.chooseDestination(
      exportableCount: 3, formats: [])
    #expect(selection == nil)
  }
}
