import EnviousWisprAppKitTestSupport
import EnviousWisprCore
@testable import EnviousWisprPostProcessing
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

  @Test("stageAndPublishSubtitle refuses replace when destination changes after stamp capture")
  func stageAndPublishSubtitleRefusesChangedStamp() async throws {
    let dir = TestTemporaryDirectory.url
      .appendingPathComponent("ew-subtitle-stamp-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let destination = dir.appendingPathComponent("Transcript.srt")
    try Data("existing".utf8).write(to: destination)
    let approved = try #require(HistoryDelivery.SubtitleDestinationStamp.read(destination))

    let outcome = await HistoryDelivery.stageAndPublishSubtitle(
      destination: destination,
      approvedStamp: approved,
      build: {
        // Simulate another save or external writer replacing the file while staging runs off-main.
        try? Data("newer-content-written-meanwhile".utf8).write(to: destination)
        return .success(
          SubtitleExportResult(
            format: .srt, cues: [], text: "stale", data: Data("stale".utf8),
            includesSpeakerNames: false, hasMultipleSpeakers: false))
      },
      checkPublish: { .allow }
    )

    guard case .failedMessage = outcome else {
      Issue.record("expected failedMessage for changed destination stamp, got \(outcome)")
      return
    }
    #expect(try Data(contentsOf: destination) == Data("newer-content-written-meanwhile".utf8))
  }
}
