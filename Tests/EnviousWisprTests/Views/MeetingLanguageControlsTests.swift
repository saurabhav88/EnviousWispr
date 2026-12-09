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
/// Auto as the transcript window's first row. When these fail, the user is offered a language the meeting engine
/// cannot use, sees the wrong language or region ticked, cannot find a language by its own name,
/// picks a meeting language that quietly changes another language setting, or finds the
/// transcript list still showing the previous engine's languages after switching.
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

  /// A transcript model row over a Whisper setup that never finishes checking, so no test here
  /// starts a real download.
  static func engineModel(_ settings: SettingsManager) -> MeetingTranscriptEngineRowModel {
    MeetingTranscriptEngineRowModel(
      environment: .init(
        settings: settings,
        whisperSetup: WhisperSetupService(
          engineMutationScope: .alwaysAllowedForTesting, readAvailability: { .notDownloaded })))
  }

  @Test(
    "#5282: the transcript window puts Auto first, the model's languages next, and offers Whisper for the rest"
  )
  func transcriptRows() throws {
    let settings = MeetingLiveWordsChoiceInitializerTests.freshSettings()
    settings.meetingLanguageMode = .locked("de")
    settings.commitMeetingLiveWordsChoice(engine: .universal, language: "de")
    let model = MeetingLiveWordsRowModel.renderFixture(settings: settings)
    let engine = Self.engineModel(settings)
    let closed = Closed()
    let parakeet = LanguagePickerContent.meetingTranscript(
      model: model, engineModel: engine, query: ""
    ) {
      closed.count += 1
    }
    let lockable = try #require(LanguageLockOptions.lockableCodes(for: .parakeet))
    #expect(parakeet.rows.count == lockable.count, "one row per language the model can write")
    #expect(parakeet.rows.allSatisfy { lockable.contains($0.code) })
    #expect(!parakeet.rows.contains { $0.id == LanguageCatalog.englishUK.code }, "no English (UK)")
    #expect(parakeet.rows.filter(\.isSelected).map(\.code) == ["de"])
    let auto = try #require(parakeet.autoRow, "Auto is the first row")
    #expect(!auto.isSelected)
    let needsWhisper = try #require(parakeet.extraSections.first).rows
    #expect(!needsWhisper.isEmpty && needsWhisper.allSatisfy { !lockable.contains($0.code) })
    let japanese = try #require(needsWhisper.first { $0.code == "ja" })
    #expect(japanese.accessibilityLabel.contains(japanese.subtitle), "VoiceOver says it switches")

    let before = Languages(settings)
    let french = try #require(parakeet.rows.first { $0.code == "fr" })
    french.action()
    #expect(settings.meetingLanguageMode == .locked("fr"))
    #expect(closed.count == 1)
    var after = Languages(settings)
    #expect(after.dictation == before.dictation, "dictation's language is untouched")
    #expect(after.live == before.live, "the live language is untouched")

    japanese.action()
    #expect(settings.meetingLanguageMode == .locked("ja"))
    #expect(settings.meetingTranscriptEngine == .whisper, "the language and Whisper together")
    after = Languages(settings)
    #expect(after.live == before.live && after.dictation == before.dictation)

    let whisper = LanguagePickerContent.meetingTranscript(
      model: model, engineModel: engine, query: ""
    ) {}
    #expect(whisper.rows.count > parakeet.rows.count)
    #expect(whisper.extraSections.allSatisfy { $0.rows.isEmpty }, "Whisper writes them all")
    #expect(whisper.rows.filter(\.isSelected).map(\.code) == ["ja"])

    try #require(whisper.autoRow).action()
    #expect(settings.meetingLanguageMode == .auto)
  }

  /// Plan §3.3 / §11 item 3: an engine switch made while the window is open re-lists it.
  @Test("the open transcript window follows a Whisper switch made while it is open")
  func transcriptWindowFollowsAPendingSwitch() async throws {
    _ = NSApplication.shared
    let settings = MeetingLiveWordsChoiceInitializerTests.freshSettings()
    final class Gate {
      let parked = FastAdmissionReadSignals()
      var reply: CheckedContinuation<WhisperSetupState, Never>?
    }
    let gate = Gate()
    let setup = WhisperSetupService(
      engineMutationScope: .alwaysAllowedForTesting,
      readAvailability: {
        await withCheckedContinuation { continuation in
          gate.reply = continuation
          gate.parked.record(nil)
        }
      })
    let engine = MeetingTranscriptEngineRowModel(
      environment: .init(settings: settings, whisperSetup: setup))

    let live = MeetingLiveWordsRowModel.renderFixture(settings: settings)
    let built = FastAdmissionReadSignals()
    final class Last { var rows = 0 }
    let last = Last()
    let sheet = LanguageLockSheet { query, dismiss in
      let content = LanguagePickerContent.meetingTranscript(
        model: live, engineModel: engine, query: query, dismiss: dismiss)
      last.rows = content.rows.count
      built.record(nil)
      return content
    }
    .environment(settings)
    let host = NSHostingView(rootView: sheet.frame(width: 460, height: 560))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 460, height: 560), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.contentView = host
    defer {
      gate.reply?.resume(returning: .notDownloaded)
      window.contentView = nil
    }
    host.layoutSubtreeIfNeeded()
    try #require(await built.wait(after: 0), "the window never rendered")
    let parakeetRows = try #require(LanguageLockOptions.lockableCodes(for: .parakeet)).count
    #expect(last.rows == parakeetRows)

    // #4578: the pick is saved at once (downloaded or not); the open window follows it.
    let baseline = built.count
    engine.select(.whisper)
    #expect(settings.meetingTranscriptEngine == .whisper)
    host.layoutSubtreeIfNeeded()
    try #require(await built.wait(after: baseline), "the open window did not re-list")
    #expect(last.rows > parakeetRows, "the window lists Whisper's languages now")
  }
}
