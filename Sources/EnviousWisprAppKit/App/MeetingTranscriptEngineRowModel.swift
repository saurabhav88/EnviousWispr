import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprServices
import Foundation

/// #3973 C3 (decision 19), #5414: the model that writes a meeting's transcript after the call, for
/// EnviousMeet > Transcription. One of the four speech models; the files are dictation's (never a
/// second download).
///
/// A model already on this Mac is saved at once. A model that still downloads is held here, in
/// memory only: the saved model writes meetings until the new one is installed and knows the
/// transcript language. It is app-owned, so the pick lands with Settings closed; a restart keeps
/// the saved model.
@MainActor
@Observable
final class MeetingTranscriptEngineRowModel {
  struct Environment {
    let settings: SettingsManager
    /// The shared Whisper setup (`WhisperSetupService`), re-read when the card appears.
    let whisperSetup: WhisperSetupService
    /// #5282: a meeting records or processes (`MeetingCoordinator.isMeetingActive`); downloads
    /// wait for it to end.
    var isMeetingActive: @MainActor () -> Bool = { false }
    /// `SpeechModelLibrary.installedSnapshot(model:)`: nil while unknown.
    var installed: @MainActor (SpeechModelID) -> Bool? = { _ in nil }
    /// `SpeechModelLibrary.requestDownload(model:)`.
    var requestDownload: @MainActor (SpeechModelID) async -> SpeechModelLibrary.DownloadRequest = {
      _ in .refused
    }
    /// The models the list shows, in list order.
    var offered: @MainActor () -> [SpeechModelID] = { SpeechModelTable.rows().map(\.model) }
  }

  @ObservationIgnored private let environment: Environment

  init(environment: Environment) {
    self.environment = environment
  }

  var selectedEngine: MeetingEngineChoice { environment.settings.meetingTranscriptEngine }

  /// Whether a meeting records or processes now.
  var isMeetingActive: Bool { environment.isMeetingActive() }

  /// Refreshes the Whisper state when the card appears.
  func appear() async {
    await environment.whisperSetup.detectState()
  }

  // MARK: - The pick

  /// The model a Download & use holds until it is installed. The saved model stays in use.
  private(set) var heldPick: SpeechModelID?
  /// The last "Download & use anyway", kept while its download is paused or failed.
  private(set) var acceptedAnyway: EngineCoordinator.AcceptedAnyway?
  /// The model last pressed with Download & use, Resume or Try Again, for the line about a
  /// download that paused or failed.
  private(set) var lastDownloadPick: SpeechModelID?
  /// A held pick that finished but does not know the transcript language chosen since.
  private(set) var languageNote: SpeechModelID?
  /// The held pick whose download has not answered yet: files already here may be under repair by
  /// this very download, so it is not used before the answer.
  @ObservationIgnored private var pickBeingDownloaded: SpeechModelID?
  /// Counts picks, so an older download's answer never touches a newer pick, the same model again
  /// included.
  @ObservationIgnored private var pickPress: UInt64 = 0

  /// Saves `engine` as the meetings' model now. It replaces a pick that still downloads.
  func select(_ engine: MeetingEngineChoice) {
    dropPick()
    environment.settings.meetingTranscriptEngine = engine
  }

  /// Saves `model` and the transcript language together: "Use {model}" for a language the saved
  /// model does not know, and "Use anyway", which sets no language.
  func use(_ model: SpeechModelID, language: LanguageMode) {
    environment.settings.meetingLanguageMode = language
    select(MeetingEngineChoice(model))
  }

  /// The person chose a transcript language: an earlier "anyway" no longer speaks for it, also
  /// when the choice is the accepted language again.
  func chooseLanguage(_ language: LanguageMode) {
    acceptedAnyway = nil
    languageNote = nil
    environment.settings.meetingLanguageMode = language
  }

  /// Holds `model` as the pick to use once it is installed, and runs its download. Refused while
  /// a meeting records or processes. `anyway` is the transcript language the person accepted the
  /// model does not know: it changes to Automatic when the model is saved.
  func useAfterDownload(_ model: SpeechModelID, anyway: String? = nil) async {
    guard MeetingDownloadAdmission.canStart(meetingActive: environment.isMeetingActive()) else {
      return
    }
    dropPick()
    let press = pickPress
    heldPick = model
    lastDownloadPick = model
    acceptedAnyway = anyway.map { EngineCoordinator.AcceptedAnyway(model: model, language: $0) }
    pickBeingDownloaded = model
    let answer = await environment.requestDownload(model)
    guard press == pickPress else { return }
    pickBeingDownloaded = nil
    switch answer {
    case .accepted, .ended(.admitted):
      settleHeldPick(press)
    case .refused, .ended:
      // Paused, failed or refused: the line keeps saying so; Resume and Try Again hold it again.
      heldPick = nil
    }
  }

  /// The person paused `model`'s download, from any screen: the held pick drops, as when its
  /// download ends without the model. The paused line and "anyway" stay for Resume.
  func personPausedDownload(_ model: SpeechModelID) {
    guard heldPick == model else { return }
    pickPress &+= 1
    heldPick = nil
    pickBeingDownloaded = nil
  }

  /// The person's Remove deleted `model`, from any screen: a later download of it is a new choice.
  /// When it was the meetings' model, the first other model here that knows the transcript
  /// language takes its place, as the Remove box says.
  func personRemovedModel(_ model: SpeechModelID) {
    if heldPick == model || lastDownloadPick == model { dropPick() }
    if languageNote == model { languageNote = nil }
    guard selectedEngine.modelID == model else { return }
    let next = environment.offered().first {
      $0 != model && environment.installed($0) == true && knowsTranscriptLanguage($0)
    }
    if let next { environment.settings.meetingTranscriptEngine = MeetingEngineChoice(next) }
  }

  private func dropPick() {
    pickPress &+= 1
    heldPick = nil
    acceptedAnyway = nil
    lastDownloadPick = nil
    languageNote = nil
    pickBeingDownloaded = nil
  }

  /// Saves the held pick once it is installed, else waits for the next change of that fact. A
  /// model that does not know the language chosen now is not used, unless the person accepted
  /// "anyway" for exactly that language; its files are kept.
  private func settleHeldPick(_ press: UInt64) {
    guard press == pickPress, let held = heldPick, held != pickBeingDownloaded else { return }
    let installed = withObservationTracking {
      environment.installed(held)
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in self?.settleHeldPick(press) }
    }
    guard installed == true else { return }
    if knowsTranscriptLanguage(held) {
      select(MeetingEngineChoice(held))
    } else if acceptedAnyway?.model == held, acceptedAnyway?.language == transcriptLanguage {
      use(held, language: .auto)
    } else {
      dropPick()
      languageNote = held
    }
  }

  // MARK: - Dictation's model

  /// Dictation's model when it differs from the meetings' (decisions 8 and 10), Cohere Large
  /// against Cohere Small included; nil when they match or dictation is turned off during
  /// meetings.
  var engineMismatch: SpeechModelID? {
    let settings = environment.settings
    guard !settings.meetingTurnsOffDictation,
      settings.selectedSpeechModel != selectedEngine.modelID
    else { return nil }
    return settings.selectedSpeechModel
  }

  // MARK: - Transcript language

  /// The set transcript language's code, nil on Automatic.
  var transcriptLanguage: String? {
    guard case .locked(let code) = environment.settings.meetingLanguageMode else { return nil }
    return code
  }

  private func knowsTranscriptLanguage(_ model: SpeechModelID) -> Bool {
    transcriptLanguage.map { LanguageLockOptions.knows(model, $0) } ?? true
  }

  /// The set transcript language when the saved model does not know it (a new meeting then runs
  /// with no language set), or nil.
  var unsupportedTranscriptLanguage: String? {
    knowsTranscriptLanguage(selectedEngine.modelID) ? nil : transcriptLanguage
  }
}
