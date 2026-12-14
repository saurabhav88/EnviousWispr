import Foundation
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
@testable import EnviousWisprServices
import EnviousWisprAppKitTestSupport

/// #3973 C3: when these fail, EnviousMeet's Transcript engine row lets the user pick a Whisper
/// that is not downloaded, starts a download during a meeting, warns about two engines when
/// there is one (or not when there are two), or offers languages the chosen engine cannot
/// transcribe.
@MainActor
@Suite("Meeting transcript engine row", .tags(.productOutcome))
struct MeetingTranscriptEngineRowModelTests {
  final class Downloads { var starts = 0 }

  struct Rig {
    let settings: SettingsManager
    let downloads: Downloads
    let setup: WhisperSetupService
    let model: MeetingTranscriptEngineRowModel

    @MainActor
    init(whisper: WhisperSetupState) {
      let settings = MeetingLiveWordsChoiceInitializerTests.freshSettings()
      let downloads = Downloads()
      self.settings = settings
      self.downloads = downloads
      setup = WhisperSetupService(
        engineMutationScope: .alwaysAllowedForTesting, readAvailability: { whisper },
        startDownload: {
          downloads.starts += 1
          return true
        })
      model = MeetingTranscriptEngineRowModel(
        environment: .init(settings: settings, whisperSetup: setup))
    }

    /// The chosen engine's lockable languages (`LanguageLockOptions`); Auto is offered beside
    /// these. No English (UK): it is dictation's British spelling choice, not a language.
    @MainActor var transcriptLanguageOptions: [LanguageCatalog.Entry] {
      LanguageLockOptions.pickerRows(
        lockableCodes: LanguageLockOptions.lockableCodes(for: model.selectedEngine.backendType),
        query: "", offersEnglishUK: false)
    }
  }

  /// #4578: the uniform rule. When this fails, picking an engine that is not downloaded does
  /// nothing, unlike dictation's Engine tab.
  @Test("either engine is saved, downloaded or not")
  func anyEngineIsSaved() {
    for whisper in [WhisperSetupState.notDownloaded, .ready] {
      let rig = Rig(whisper: whisper)
      rig.model.select(.whisper)
      #expect(rig.settings.meetingTranscriptEngine == .whisper)
      rig.model.select(.parakeet)
      #expect(rig.settings.meetingTranscriptEngine == .parakeet)
    }
  }

  @Test("#5282: a refused setup puts the previous model back, never over a newer choice")
  func setupUndoKeepsNewerChoice() async throws {
    let settings = MeetingLiveWordsChoiceInitializerTests.freshSettings()
    settings.meetingTranscriptEngine = .parakeet
    let setup = WhisperSetupService(
      engineMutationScope: .alwaysAllowedForTesting, readAvailability: { .notDownloaded })
    let model = MeetingTranscriptEngineRowModel(
      environment: .init(settings: settings, whisperSetup: setup))
    let undo = model.selectForSetup(.whisper)
    #expect(settings.meetingTranscriptEngine == .whisper, "the press picks it at once")
    undo()
    #expect(settings.meetingTranscriptEngine == .parakeet, "refused: the previous choice is back")

    let later = model.selectForSetup(.whisper)
    model.select(.whisper)  // a newer pick of the same model is the user's own
    later()
    #expect(settings.meetingTranscriptEngine == .whisper, "a newer pick of Whisper survives")
    let again = model.selectForSetup(.parakeet)
    model.select(.whisper)
    again()
    #expect(settings.meetingTranscriptEngine == .whisper, "a newer other model survives")
    let beforeLock = model.selectForSetup(.whisper)
    settings.meetingLanguageMode = .locked("cy")  // a language chosen since may need Whisper
    beforeLock()
    #expect(settings.meetingTranscriptEngine == .whisper, "a newer language keeps the model")
  }

  @Test("#5282: Switch to Whisper is offered during a meeting only when Whisper is ready")
  func switchToWhisperGate() async throws {
    final class Activity { var active = false }
    let activity = Activity()
    let settings = MeetingLiveWordsChoiceInitializerTests.freshSettings()
    let setup = WhisperSetupService(
      engineMutationScope: .alwaysAllowedForTesting, readAvailability: { .notDownloaded })
    setup.isDictationInFlight = { false }
    setup.isMeetingActive = { activity.active }
    await setup.detectState()
    let model = MeetingTranscriptEngineRowModel(
      environment: .init(
        settings: settings, whisperSetup: setup, isMeetingActive: { activity.active }))
    try #require(!model.whisperReady)
    #expect(model.canSwitchToWhisper, "idle: the press can start setup")
    activity.active = true
    #expect(!model.canSwitchToWhisper, "a meeting runs and Whisper is not here")
  }

  /// #5282 review: a Needs Whisper pick saves the engine and language but never starts setup
  /// while Whisper's leftover files are being removed.
  @Test("#5282: a Whisper language pick during a Whisper removal saves but starts no download")
  func whisperPickDuringRemoval() async throws {
    final class Park { var removal: CheckedContinuation<WhisperRemoveNotice?, Never>? }
    let park = Park()
    let parked = FastAdmissionReadSignals()
    let settings = MeetingLiveWordsChoiceInitializerTests.freshSettings()
    let setup = WhisperSetupService(
      engineMutationScope: .alwaysAllowedForTesting, readAvailability: { .notDownloaded },
      removeModelAction: {
        await withCheckedContinuation { continuation in
          park.removal = continuation
          parked.record(nil)
        }
      })
    setup.isDictationInFlight = { false }
    setup.isMeetingActive = { false }
    await setup.detectState()
    let model = MeetingTranscriptEngineRowModel(
      environment: .init(settings: settings, whisperSetup: setup))
    setup.removeModel()
    try #require(setup.isRemoving)
    try #require(await parked.wait(after: 0), "the removal never started")
    #expect(model.lockOnWhisper("de") == false, "no setup while the files are removed")
    #expect(settings.meetingTranscriptEngine == .whisper)
    #expect(settings.meetingLanguageMode == .locked("de"))
    park.removal?.resume(returning: nil)
  }

  @Test("the two-engines warning shows exactly when meetings and dictation use different engines")
  func mismatchWarning() async {
    let rig = Rig(whisper: .ready)
    rig.settings.meetingTurnsOffDictation = false
    rig.settings.selectedBackend = .parakeet
    #expect(rig.model.engineMismatch == nil, "Parakeet and Parakeet")
    rig.model.select(.whisper)
    #expect(rig.model.engineMismatch == .whisper)
    rig.settings.selectedBackend = .whisper
    #expect(rig.model.engineMismatch == nil, "Whisper and Whisper")
    rig.model.select(.parakeet)
    #expect(rig.model.engineMismatch == .parakeet)
    rig.settings.meetingTurnsOffDictation = true
    #expect(rig.model.engineMismatch == nil, "no dictation during meetings, no warning")
  }

  @Test("the language list follows the engine; a language the engine cannot transcribe is named")
  func languagesFollowTheEngine() async {
    let rig = Rig(whisper: .ready)
    let parakeet = rig.transcriptLanguageOptions
    let expected = LanguageCatalog.pickerEntries.filter {
      ParakeetBackend.lockableLanguageCodes.contains($0.lockCode) && $0 != LanguageCatalog.englishUK
    }
    #expect(parakeet == expected, "Parakeet's languages, one row each")
    #expect(!parakeet.contains(LanguageCatalog.englishUK), "British spelling is dictation's choice")
    rig.model.select(.whisper)
    let whisper = rig.transcriptLanguageOptions
    #expect(whisper.count > parakeet.count)
    #expect(whisper.contains { $0.code == "haw" })

    rig.settings.meetingLanguageMode = .locked("haw")
    #expect(rig.model.unsupportedTranscriptLanguage == nil)
    rig.model.select(.parakeet)
    #expect(rig.model.unsupportedTranscriptLanguage == "haw")
  }
}
