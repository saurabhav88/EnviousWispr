import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprServices
import Foundation

/// #3973 C3 (decision 19): EnviousMeet > Models' Transcript engine row. Parakeet or Whisper
/// Large v3 Turbo, either selectable downloaded or not (#4578); each card's status line is the
/// shared `SpeechEngineStatusRow` (one model per engine for dictation and meetings, never a
/// second download). Owns the transcript language list too, which follows the engine.
@MainActor
@Observable
final class MeetingTranscriptEngineRowModel {
  struct Environment {
    let settings: SettingsManager
    /// The shared Whisper setup (`WhisperSetupService`): its state, Download and Cancel.
    let whisperSetup: WhisperSetupService
    /// #5282: a meeting records or processes (`MeetingCoordinator.isMeetingActive`); Whisper's
    /// setup waits for it to end.
    var isMeetingActive: @MainActor () -> Bool = { false }
  }

  @ObservationIgnored private let environment: Environment

  init(environment: Environment) {
    self.environment = environment
  }

  var selectedEngine: MeetingEngineChoice { environment.settings.meetingTranscriptEngine }

  /// Refreshes the Whisper state when the row appears (the shared status line reads it).
  func appear() async {
    await environment.whisperSetup.detectState()
  }

  /// #4578: saves `engine`, downloaded or not (the uniform rule of both Settings tabs). A
  /// missing engine's card says Set up model, and a meeting uses the other downloaded engine
  /// until it is back.
  func select(_ engine: MeetingEngineChoice) {
    selectionRevision += 1
    environment.settings.meetingTranscriptEngine = engine
  }

  /// Every pick bumps this, so a refused setup's rollback never undoes a newer pick, even of the
  /// same model.
  @ObservationIgnored private var selectionRevision = 0

  /// #5282: a card's Set up model or Resume picks it at once. The returned closure puts the
  /// previous choice back (for a refused download), only while this pick is still the saved one.
  func selectForSetup(_ engine: MeetingEngineChoice) -> @MainActor () -> Void {
    let previous = environment.settings.meetingTranscriptEngine
    let language = environment.settings.meetingLanguageMode
    select(engine)
    let mine = selectionRevision
    return { [weak self] in
      // A transcript language chosen since may rely on this model (a Whisper-only lock), so a
      // language change keeps the pick too (#5282 review).
      guard let self, previous != engine, self.selectionRevision == mine,
        self.environment.settings.meetingTranscriptEngine == engine,
        self.environment.settings.meetingLanguageMode == language
      else { return }
      self.select(previous)
    }
  }

  /// The warning when meetings and dictation use different engines (decisions 8 and 10), unless
  /// dictation is already turned off during meetings. Nil when they match.
  var engineMismatch: MeetingEngineChoice? {
    let settings = environment.settings
    guard !settings.meetingTurnsOffDictation,
      selectedEngine.backendType != settings.selectedBackend
    else { return nil }
    return selectedEngine
  }

  // MARK: - Transcript language

  /// #5282: the transcript language window's "Needs Whisper" row: saves the language lock and
  /// Whisper together, then asks for Whisper's setup only when its model is not downloaded and no
  /// meeting is active (a paused, checking or failed setup keeps its own actions). Returns
  /// whether setup was requested.
  @discardableResult
  func lockOnWhisper(_ code: String) -> Bool {
    environment.settings.meetingLanguageMode = .locked(code)
    select(.whisper)
    // The shared setup row's gates: no download while a meeting runs or Whisper's files are
    // being removed (a removal cancels the transfer and deletes its files).
    guard environment.whisperSetup.setupState == .notDownloaded,
      !environment.whisperSetup.isRemoving,
      MeetingDownloadAdmission.canStart(meetingActive: environment.isMeetingActive())
    else { return false }
    environment.whisperSetup.downloadModel()
    return true
  }

  /// #5282: the unsupported-language note's Switch to Whisper: keeps the lock, selects Whisper
  /// and asks for its setup on the same terms as `lockOnWhisper`.
  @discardableResult
  func switchToWhisper() -> Bool {
    guard case .locked(let code) = environment.settings.meetingLanguageMode else {
      select(.whisper)
      return false
    }
    return lockOnWhisper(code)
  }

  /// #5282: whether `lockOnWhisper` would start Whisper's download now, so the row says so first.
  var whisperDownloadStartsOnSwitch: Bool {
    environment.whisperSetup.setupState == .notDownloaded && !environment.whisperSetup.isRemoving
      && MeetingDownloadAdmission.canStart(meetingActive: environment.isMeetingActive())
  }

  /// Whether Whisper's model is on this Mac now.
  var whisperReady: Bool { environment.whisperSetup.setupState == .ready }

  /// Whether a meeting records or processes now.
  var isMeetingActive: Bool { environment.isMeetingActive() }

  /// #5282: Switch to Whisper is offered when Whisper is ready or its setup can start now (no
  /// meeting active), so a press never saves a model that cannot run for the next meeting.
  var canSwitchToWhisper: Bool { whisperReady || !isMeetingActive }

  /// The chosen engine's lockable languages (`LanguageLockOptions`); Auto is offered beside
  /// these. No English (UK): it is dictation's British spelling choice, not a language.
  var transcriptLanguageOptions: [LanguageCatalog.Entry] {
    LanguageLockOptions.pickerRows(
      lockableCodes: LanguageLockOptions.lockableCodes(for: selectedEngine.backendType),
      query: "", offersEnglishUK: false)
  }

  /// The locked transcript language when the chosen engine cannot decode it (a new meeting then
  /// runs with Auto), or nil.
  var unsupportedTranscriptLanguage: String? {
    guard case .locked(let code) = environment.settings.meetingLanguageMode,
      !MeetingWiring.engineSupports(selectedEngine, code)
    else { return nil }
    return code
  }
}
