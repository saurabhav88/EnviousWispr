import AppKit
import EnviousWisprCore
import Foundation
import Observation
import SwiftUI
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprAppKit
@testable import EnviousWisprServices

/// #4320 / #5282: EnviousMeet's two language windows (Live Preview language, Transcript language),
/// Automatic as the transcript window's first row. When these fail, the user is offered a language the meeting engine
/// cannot use, sees the wrong language or region ticked, cannot find a language by its own name,
/// or picks a meeting language that quietly changes another language setting.
@MainActor
@Suite("EnviousMeet language windows (#4320)", .tags(.productOutcome))
struct MeetingLanguageControlsTests {

  /// Records an observed change of one value (subject-side signal, bounded by the hang net).
  static func onChange(_ read: @escaping @MainActor () -> Void) -> FastAdmissionReadSignals {
    let signal = FastAdmissionReadSignals()
    withObservationTracking {
      read()
    } onChange: {
      Task { @MainActor in signal.record(nil) }
    }
    return signal
  }

  final class Closed { var count = 0 }

  /// The three language settings a meeting language control must keep apart.
  struct Languages: Equatable {
    let dictation: LanguageMode
    let live: String?
    let transcript: LanguageMode
    @MainActor init(_ settings: SettingsManager) {
      dictation = settings.languageMode
      live = settings.meetingLiveWordsLanguage
      transcript = settings.meetingLanguageMode
    }
  }

  // MARK: - Live Preview language

  @Test(
    "the live window lists Apple's exact tags, two regions as two rows, and ticks only the saved one"
  )
  func liveRows() async throws {
    let settings = MeetingLiveWordsChoiceInitializerTests.freshSettings()
    settings.commitMeetingLiveWordsChoice(engine: .apple, language: "en-US")
    let model = MeetingLiveWordsRowModel.renderFixture(
      settings: settings, appleTags: ["de-DE", "en-GB", "en-US"])
    await model.appear()
    try #require(model.selectedEngine == .apple)
    let content = LanguagePickerContent.meetingLive(model: model, query: "") {}
    // #5282: installed languages first, the rest under "Needs a download".
    let all = content.rows + content.extraSections.flatMap(\.rows)
    #expect(content.rows.map(\.code) == ["en-US"], "on this Mac")
    #expect(Set(all.map(\.code)) == ["de-DE", "en-GB", "en-US"])
    #expect(Set(all.map(\.id)).count == 3, "each region is its own row")
    #expect(all.filter(\.isSelected).map(\.code) == ["en-US"], "only the saved region")
    #expect(content.autoRow == nil && content.recents.isEmpty, "no Automatic, no Recent")
    // Voice Control: the spoken name includes the native name the row shows.
    let german = try #require(all.first { $0.code == "de-DE" })
    #expect(
      german.accessibilityLabel.contains(german.nativeName),
      "\(german.accessibilityLabel) names \(german.nativeName)")
    #expect(
      LanguagePickerContent.accessibilityLabel(
        displayName: "English (United States)", nativeName: "English (United States)")
        == "English (United States)", "a name the same in both is said once")
    let gb = LanguagePickerContent.meetingLive(model: model, query: "en-gb") {}
    #expect((gb.rows + gb.extraSections.flatMap(\.rows)).map(\.code) == ["en-GB"])
    let none = LanguagePickerContent.meetingLive(model: model, query: "zzzz") {}
    #expect(none.rows.isEmpty && none.extraSections.flatMap(\.rows).isEmpty)
  }

  @Test("the live window finds a Universal language by its own name")
  func liveSearchFindsNativeNames() async throws {
    let settings = MeetingLiveWordsChoiceInitializerTests.freshSettings()
    settings.commitMeetingLiveWordsChoice(engine: .universal, language: "en")
    let model = MeetingLiveWordsRowModel.renderFixture(settings: settings)
    await model.appear()
    try #require(model.selectedEngine == .universal)
    let german = try #require(
      LanguagePickerContent.meetingLive(model: model, query: "") {}.rows.first { $0.code == "de" })
    try #require(
      !german.displayName.lowercased().contains("deutsch"), "the search must reach the native name")
    #expect(
      LanguagePickerContent.meetingLive(model: model, query: "Deutsch") {}.rows.map(\.code) == [
        "de"
      ])
  }

  @Test("a live choice saves only the meeting's live language and closes the window")
  func liveChoiceIsTheMeetings() async throws {
    let settings = MeetingLiveWordsChoiceInitializerTests.freshSettings()
    settings.commitMeetingLiveWordsChoice(engine: .apple, language: "en-US")
    settings.meetingLanguageMode = .locked("fr")
    let model = MeetingLiveWordsRowModel.renderFixture(settings: settings)
    await model.appear()
    let before = Languages(settings)
    let closed = Closed()
    // #5282: German is not on this Mac, so it sits under "Needs a download"; a pick saves it.
    let german = try #require(
      LanguagePickerContent.meetingLive(model: model, query: "") { closed.count += 1 }
        .extraSections.flatMap(\.rows).first { $0.code == "de-DE" })
    let saved = Self.onChange { _ = settings.meetingLiveWordsLanguage }
    german.action()
    try #require(await saved.wait(after: 0), "the live language was never saved")
    #expect(settings.meetingLiveWordsLanguage == "de-DE")
    #expect(closed.count == 1)
    let after = Languages(settings)
    #expect(after.dictation == before.dictation, "dictation's language is untouched")
    #expect(after.transcript == before.transcript, "the transcript language is untouched")
  }

  // MARK: - Transcript language

  private func models(_ inUse: SpeechModelID, installed: Set<SpeechModelID>)
    -> DictationLanguageModels
  {
    DictationLanguageModels(
      inUse: inUse, installed: installed, offered: SpeechModelTable.allRows().map(\.model),
      name: { SpeechModelTable.row(for: $0).name })
  }

  @Test(
    "the transcript window: Automatic first, the model's languages, then those that need another model"
  )
  func transcriptRows() throws {
    var picked: [String?] = []
    var asked: [LanguageCatalog.Entry] = []
    let parakeet = models(.parakeet, installed: [.parakeet, .whisper])
    let content = LanguagePickerContent.meetingTranscript(
      models: parakeet, language: .locked("de"), query: "",
      select: { picked.append($0?.lockCode) }, askAnotherModel: { asked.append($0) })
    let lockable = try #require(LanguageLockOptions.lockableCodes(for: .parakeet))
    #expect(content.title == "Transcript language")
    #expect(content.heading == "WORKS WITH PARAKEET ULTRA")
    #expect(Set(content.rows.map(\.code)) == lockable)
    #expect(content.recents.isEmpty)
    let needs = try #require(content.extraSections.first)
    #expect(needs.heading == "NEEDS ANOTHER MODEL")
    #expect(!needs.rows.isEmpty && needs.rows.allSatisfy { !lockable.contains($0.code) })
    #expect(
      !(content.rows + needs.rows).contains { $0.id == LanguageCatalog.englishUK.code },
      "no English (UK)")
    #expect(content.rows.filter(\.isSelected).map(\.code) == ["de"])
    let automatic = try #require(content.autoRow)
    #expect(automatic.title == "Automatic" && automatic.subtitle == "No language is set.")
    #expect(!automatic.isSelected)

    try #require(content.rows.first { $0.code == "fr" }).action()
    automatic.action()
    #expect(picked == ["fr", nil])
    // A language the model does not know changes nothing: the box asks first.
    try #require(needs.rows.first { $0.code == "hi" }).action()
    #expect(picked.count == 2 && asked.map(\.code) == ["hi"])
    let box = try #require(LanguageNeedsModelPrompt.make(language: asked[0], models: parakeet))
    #expect(box.primary == .use(.whisper) && box.primaryTitle == "Use Whisper")
    let none = try #require(
      LanguageNeedsModelPrompt.make(
        language: asked[0], models: models(.parakeet, installed: [.parakeet])))
    #expect(none.primary == .seeModels && none.primaryTitle == "See models")
  }

  @Test("the transcript window's choice never reaches dictation's or Live Preview's language")
  func transcriptChoiceIsTheMeetings() {
    let settings = MeetingLiveWordsChoiceInitializerTests.freshSettings()
    settings.meetingTranscriptEngine = .parakeet
    settings.commitMeetingLiveWordsChoice(engine: .universal, language: "de")
    let engine = MeetingTranscriptEngineRowModel(
      environment: .init(
        settings: settings,
        whisperSetup: WhisperSetupService(
          engineMutationScope: .alwaysAllowedForTesting, readAvailability: { .notDownloaded })))
    let before = Languages(settings)
    engine.chooseLanguage(.locked("fr"))
    #expect(settings.meetingLanguageMode == .locked("fr"))
    engine.use(.whisper, language: .locked("hi"))
    #expect(settings.meetingLanguageMode == .locked("hi"))
    #expect(settings.meetingTranscriptEngine == .whisper, "the language and the model together")
    let after = Languages(settings)
    #expect(after.dictation == before.dictation && after.live == before.live)
  }
}
