import AppKit
import EnviousWisprCore
import Foundation
import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// #4287 PR 2, #5414: EnviousMeet's Transcription tab.
///
/// When these fail, Settings search offers a meeting model the list does not have or names it
/// differently, the model card is cut off in a narrow window, or a Live Preview engine card shows
/// a wrong model, size or language count.
@MainActor
@Suite("EnviousMeet Transcription tab (#4287)", .tags(.productOutcome))
struct MeetingModelsTabTests {
  @Test("Settings search lists the meeting models as the model list does, with no Apple card")
  func transcriptPlaces() {
    let ids: [SettingsMapID] = [
      .meetingTranscriptEngineParakeet, .meetingTranscriptEngineCohereLarge,
      .meetingTranscriptEngineCohereSmall, .meetingTranscriptEngineWhisper,
    ]
    let choices = SettingsMap.nodes.filter {
      $0.parent == .meetingTranscriptEngine && $0.id != .meetingTranscriptEngineChange
    }
    #expect(choices.map(\.id) == ids)
    #expect(
      ids.map { SettingsMapRef.id($0).title } == SpeechModelTable.allRows().map(\.name))
    #expect(choices.allSatisfy { $0.target == .meetingTranscriptEngine })
  }

  @Test("a Mac without Cohere is not offered its meeting models in search")
  func cohereOffer() {
    for id in [
      SettingsMapID.meetingTranscriptEngineCohereLarge, .meetingTranscriptEngineCohereSmall,
    ] {
      #expect(SettingsMap.isOfferedOnThisMac(id, cohereOffered: true))
      #expect(!SettingsMap.isOfferedOnThisMac(id, cohereOffered: false))
    }
    #expect(SettingsMap.isOfferedOnThisMac(.meetingTranscriptEngineWhisper, cohereOffered: false))
  }

  /// The narrowest real window is 750 points wide; its page is 508.
  @Test(
    "the model card fits the narrowest page in every state",
    arguments: [
      SpeechModelCard.Shown.closed, .open(.choose), .open(.remove),
    ])
  func cardFitsTheNarrowestPage(_ shown: SpeechModelCard.Shown) {
    _ = NSApplication.shared
    let facts = SpeechModelPage.Facts(
      place: .meetings, rows: SpeechModelTable.rows(cohereOffered: true), selected: .cohereSmall,
      installs: [
        .parakeet: .ready, .cohereSmall: .ready, .cohereLarge: .downloading(percent: 42),
      ], language: "de", languageName: "German", heldPick: .cohereLarge, memoryGiB: 8,
      meetingModel: .cohereSmall, dictationModel: .parakeet)
    let card = SpeechModelCard(
      facts: facts, shown: shown, open: {}, close: {}, enterRemove: {}, press: { _, _ in },
      note: SpeechModelPage.twoModelsNote(dictation: .parakeet, facts).map {
        .init(text: $0, button: MeetingsCopy.turnsOffDictationTitle, action: {})
      })
    let width = SettingsRenderGeometry.pageWidth(window: 750) - 2 * SettingsLayout.contentH
    let size = NSHostingController(rootView: card).sizeThatFits(
      in: CGSize(width: width, height: .greatestFiniteMagnitude))
    #expect(size.width <= width + 0.5, "\(shown): \(size) in \(width)")
    #expect(size.height > 60 && size.height < 2_000, "\(shown): \(size)")
  }

  @Test("the Live words cards' map titles are the names the cards show")
  func liveWordsTitles() {
    for engine in MeetingLiveWordsEngineCards.order {
      #expect(
        SettingsMapRef.id(engine.meetingLiveWordsMapID).title
          == MeetingLiveWordsEngineCards.title(engine))
    }
  }

  // MARK: - #4320 live engine spec tables

  @Test("the Apple live card shows model, Apple's per-language download and its supported locale count, no Runs on")
  func appleLiveSpecs() {
    let rows = MeetingLiveWordsEngineCards.specs(.apple, appleLanguageCount: 12)
    #expect(rows.map(\.label) == ["Model", "Download size", "Languages"])
    #expect(rows.map(\.value) == ["Apple Speech", "Language download from Apple", "12 languages"])
    #expect(
      MeetingLiveWordsEngineCards.specs(.apple, appleLanguageCount: 0).map(\.value).last
        == "0 languages", "the supported count is always shown, even zero")
  }

  @Test("the Universal live card shows Whisper Small, its download, 99 languages (no Cantonese) and the GPU")
  func universalLiveSpecs() {
    let rows = MeetingLiveWordsEngineCards.specs(.universal, appleLanguageCount: 12)
    #expect(rows.map(\.label) == ["Model", "Download size", "Languages", "Runs on"])
    #expect(rows.map(\.value) == ["Whisper Small", "270 MB", "99 languages", "Apple GPU"])
  }

  @Test("the Universal download size is the preview delivery manifest's total")
  func universalSizeFollowsTheManifest() throws {
    #expect(
      EngineChoicePresentation.whisperPreviewDownloadBytes
        == (try EngineChoicePresentationTests.totalBytes("whisper-preview-delivery-manifest.json")))
  }
}
