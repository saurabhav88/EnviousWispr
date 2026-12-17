import EnviousWisprAppKitTestSupport
import EnviousWisprModelDelivery
import Foundation
import Observation
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
@testable import EnviousWisprServices

/// #3973 C3, #5414: when these fail, EnviousMeet switches to a model that is still downloading or
/// that cannot write the meetings' language, loses a model the person picked, starts a download
/// during a meeting, or warns about two models when there is one (or not when there are two).
@MainActor
@Suite("Meeting transcript engine row", .tags(.productOutcome))
struct MeetingTranscriptEngineRowModelTests {
  /// What the model library reports, observable like the real one.
  @MainActor @Observable
  final class Library {
    var installed: Set<SpeechModelID> = []
    var isMeetingActive = false
    @ObservationIgnored var requests: [SpeechModelID] = []
    /// The answer to each model's download request, given when its latch opens.
    @ObservationIgnored var answers: [SpeechModelID: SpeechModelLibrary.DownloadRequest] = [:]
    @ObservationIgnored var latches: [SpeechModelID: AsyncLatch] = [:]
  }

  @MainActor
  struct Rig {
    let settings: SettingsManager
    let library = Library()
    let model: MeetingTranscriptEngineRowModel

    init(installed: Set<SpeechModelID> = [.parakeet], settings: SettingsManager? = nil) {
      let settings = settings ?? MeetingLiveWordsChoiceInitializerTests.freshSettings()
      self.settings = settings
      library.installed = installed
      let library = library
      model = MeetingTranscriptEngineRowModel(
        environment: .init(
          settings: settings,
          whisperSetup: WhisperSetupService(
            engineMutationScope: .alwaysAllowedForTesting, readAvailability: { .ready }),
          isMeetingActive: { library.isMeetingActive },
          installed: { library.installed.contains($0) },
          requestDownload: { model in
            library.requests.append(model)
            await library.latches[model]?.wait()
            return library.answers[model] ?? .ended(.admitted)
          },
          offered: { SpeechModelID.allCases }))
    }
  }

  // MARK: - The pick

  @Test("a model on this Mac is saved at once")
  func pickIsSaved() {
    let rig = Rig(installed: [.parakeet, .cohereSmall])
    rig.model.select(.cohereSmall)
    #expect(rig.settings.meetingTranscriptEngine == .cohereSmall)
    rig.model.select(.parakeet)
    #expect(rig.settings.meetingTranscriptEngine == .parakeet)
  }

  @Test("a model that downloads is saved only when it is installed")
  func heldPickWaits() async {
    let rig = Rig()
    rig.settings.meetingTranscriptEngine = .parakeet
    let latch = AsyncLatch()
    rig.library.latches[.cohereSmall] = latch
    let press = Task { await rig.model.useAfterDownload(.cohereSmall) }
    await latch.waitUntilWaiting()
    #expect(rig.model.heldPick == .cohereSmall)
    #expect(rig.settings.meetingTranscriptEngine == .parakeet, "the old model writes meanwhile")

    rig.library.installed.insert(.cohereSmall)
    latch.release()
    await press.value
    #expect(rig.settings.meetingTranscriptEngine == .cohereSmall)
    #expect(rig.model.heldPick == nil)
    #expect(rig.library.requests == [.cohereSmall])
  }

  @Test("an accepted download is saved when the install fact arrives later")
  func heldPickObservesInstall() async {
    let rig = Rig()
    rig.settings.meetingTranscriptEngine = .parakeet
    rig.library.answers[.cohereSmall] = .accepted
    await rig.model.useAfterDownload(.cohereSmall)
    #expect(rig.model.heldPick == .cohereSmall)
    #expect(rig.settings.meetingTranscriptEngine == .parakeet)

    let saved = AsyncLatch()
    withObservationTracking {
      _ = rig.model.heldPick
    } onChange: {
      Task { @MainActor in saved.release() }
    }
    rig.library.installed.insert(.cohereSmall)
    await saved.wait()
    #expect(rig.settings.meetingTranscriptEngine == .cohereSmall)
  }

  @Test("a pause drops an accepted pick: a later install from elsewhere does not switch meetings")
  func pauseDropsAcceptedPick() async {
    let rig = Rig()
    rig.settings.meetingTranscriptEngine = .parakeet
    rig.library.answers[.whisper] = .accepted
    await rig.model.useAfterDownload(.whisper)
    #expect(rig.model.heldPick == .whisper)

    rig.model.personPausedDownload(.whisper)
    #expect(rig.model.heldPick == nil)
    #expect(rig.model.lastDownloadPick == .whisper, "the paused line stays")
    rig.library.installed.insert(.whisper)
    // The install observer answers on a main-actor task: give it turns to run.
    for _ in 0..<20 { await Task.yield() }
    #expect(rig.settings.meetingTranscriptEngine == .parakeet)
  }

  @Test("a finished model that does not know the language chosen meanwhile is not used")
  func languageChangedMeanwhile() async {
    let rig = Rig(installed: [.whisper])
    rig.settings.meetingTranscriptEngine = .whisper
    let latch = AsyncLatch()
    rig.library.latches[.cohereSmall] = latch
    let press = Task { await rig.model.useAfterDownload(.cohereSmall) }
    await latch.waitUntilWaiting()
    rig.model.chooseLanguage(.locked("cy"))
    rig.library.installed.insert(.cohereSmall)
    latch.release()
    await press.value
    #expect(rig.settings.meetingTranscriptEngine == .whisper)
    #expect(rig.settings.meetingLanguageMode == .locked("cy"), "the language is the person's")
    #expect(rig.model.heldPick == nil)
    #expect(rig.model.languageNote == .cohereSmall, "the card says why")
  }

  @Test("Download & use anyway sets Automatic with the model, for exactly that language")
  func anywayIsForOneLanguage() async {
    for (later, expected) in [
      (nil, MeetingEngineChoice.cohereSmall), ("haw", .whisper), ("cy", .whisper),
    ] as [(String?, MeetingEngineChoice)] {
      let rig = Rig(installed: [.whisper])
      rig.settings.meetingTranscriptEngine = .whisper
      rig.settings.meetingLanguageMode = .locked("cy")
      let latch = AsyncLatch()
      rig.library.latches[.cohereSmall] = latch
      let press = Task { await rig.model.useAfterDownload(.cohereSmall, anyway: "cy") }
      await latch.waitUntilWaiting()
      if let later { rig.model.chooseLanguage(.locked(later)) }
      rig.library.installed.insert(.cohereSmall)
      latch.release()
      await press.value
      #expect(rig.settings.meetingTranscriptEngine == expected, "\(later ?? "unchanged")")
      #expect(rig.settings.meetingLanguageMode == (later.map { .locked($0) } ?? .auto))
    }
  }

  @Test("a newer pick wins over a download that finishes later")
  func newerPickWins() async {
    let rig = Rig(installed: [.parakeet, .whisper])
    let first = AsyncLatch()
    let second = AsyncLatch()
    rig.library.latches = [.cohereLarge: first, .cohereSmall: second]
    let large = Task { await rig.model.useAfterDownload(.cohereLarge) }
    await first.waitUntilWaiting()
    let small = Task { await rig.model.useAfterDownload(.cohereSmall) }
    await second.waitUntilWaiting()
    rig.library.installed.insert(.cohereLarge)
    first.release()
    await large.value
    #expect(rig.model.heldPick == .cohereSmall, "the older answer leaves the newer pick alone")
    #expect(rig.settings.meetingTranscriptEngine == .parakeet)

    rig.model.select(.whisper)
    rig.library.installed.insert(.cohereSmall)
    second.release()
    await small.value
    #expect(rig.settings.meetingTranscriptEngine == .whisper, "a direct pick is the newest")
  }

  @Test("a paused download keeps the yes to anyway; nothing is switched on")
  func pausedKeepsConsent() async {
    let rig = Rig(installed: [.whisper])
    rig.settings.meetingTranscriptEngine = .whisper
    rig.settings.meetingLanguageMode = .locked("cy")
    rig.library.answers[.cohereSmall] = .ended(.cancelled(resumable: true))
    await rig.model.useAfterDownload(.cohereSmall, anyway: "cy")
    #expect(rig.model.heldPick == nil)
    #expect(rig.model.lastDownloadPick == .cohereSmall)
    #expect(rig.model.acceptedAnyway == .init(model: .cohereSmall, language: "cy"))
    #expect(rig.settings.meetingTranscriptEngine == .whisper)
    rig.model.chooseLanguage(.locked("cy"))
    #expect(rig.model.acceptedAnyway == nil, "a language choice asks again")
  }

  @Test("a restart keeps the saved model: the pending pick is memory only")
  func restartKeepsTheSavedModel() async {
    let rig = Rig()
    rig.settings.meetingTranscriptEngine = .parakeet
    rig.library.answers[.cohereSmall] = .accepted
    await rig.model.useAfterDownload(.cohereSmall)
    let next = Rig(installed: [.parakeet, .cohereSmall], settings: rig.settings)
    #expect(next.model.heldPick == nil)
    #expect(next.model.selectedEngine == .parakeet)
  }

  @Test("no download starts while a meeting runs, and an earlier pick stays")
  func noDownloadDuringAMeeting() async {
    let rig = Rig()
    rig.library.answers[.cohereSmall] = .accepted
    await rig.model.useAfterDownload(.cohereSmall)
    rig.library.isMeetingActive = true
    await rig.model.useAfterDownload(.whisper)
    #expect(rig.library.requests == [.cohereSmall])
    #expect(rig.model.heldPick == .cohereSmall)
  }

  @Test("Use with a language saves both, and replaces a pending pick")
  func useWithLanguage() async {
    let rig = Rig(installed: [.parakeet, .whisper])
    rig.library.answers[.cohereSmall] = .accepted
    await rig.model.useAfterDownload(.cohereSmall)
    rig.model.use(.whisper, language: .locked("cy"))
    #expect(rig.settings.meetingTranscriptEngine == .whisper)
    #expect(rig.settings.meetingLanguageMode == .locked("cy"))
    #expect(rig.model.heldPick == nil)
  }

  @Test("removing the meetings' model uses the first model here that knows the language")
  func removingTheMeetingModel() {
    let rig = Rig(installed: [.whisper, .cohereSmall])
    rig.settings.meetingTranscriptEngine = .parakeet
    rig.settings.meetingLanguageMode = .locked("cy")
    rig.model.personRemovedModel(.cohereLarge)
    #expect(rig.settings.meetingTranscriptEngine == .parakeet, "another model's removal")
    rig.model.personRemovedModel(.parakeet)
    #expect(rig.settings.meetingTranscriptEngine == .whisper, "Cohere does not know Welsh")
    rig.library.installed = []
    rig.model.personRemovedModel(.whisper)
    #expect(rig.settings.meetingTranscriptEngine == .whisper, "nothing here: the choice is kept")
  }

  // MARK: - Dictation's model

  @Test("the two-models note names dictation's model exactly when it is another model")
  func mismatch() {
    let rig = Rig()
    rig.settings.meetingTurnsOffDictation = false
    for dictation in SpeechModelID.allCases {
      for meeting in SpeechModelID.allCases {
        rig.settings.selectedSpeechModel = dictation
        rig.settings.meetingTranscriptEngine = MeetingEngineChoice(meeting)
        #expect(
          rig.model.engineMismatch == (dictation == meeting ? nil : dictation),
          "dictation \(dictation), meetings \(meeting)")
      }
    }
    rig.settings.selectedSpeechModel = .cohereLarge
    rig.settings.meetingTranscriptEngine = .cohereSmall
    #expect(rig.model.engineMismatch == .cohereLarge, "two sizes are two models")
    rig.settings.meetingTurnsOffDictation = true
    #expect(rig.model.engineMismatch == nil, "no dictation during meetings, no note")
  }

  // MARK: - Transcript language

  @Test("a language the meetings' model cannot write is named, for every model")
  func unsupportedLanguage() {
    let rig = Rig()
    let knows: [SpeechModelID: Set<String>] = [
      .parakeet: ["de"], .whisper: ["de", "ja", "haw"], .cohereLarge: ["de", "ja"],
      .cohereSmall: ["de", "ja"],
    ]
    for model in SpeechModelID.allCases {
      rig.settings.meetingTranscriptEngine = MeetingEngineChoice(model)
      rig.settings.meetingLanguageMode = .auto
      #expect(rig.model.unsupportedTranscriptLanguage == nil)
      for code in ["de", "ja", "haw"] {
        rig.settings.meetingLanguageMode = .locked(code)
        let expected = knows[model]?.contains(code) == true ? nil : code
        #expect(rig.model.unsupportedTranscriptLanguage == expected, "\(model) \(code)")
      }
    }
  }
}
