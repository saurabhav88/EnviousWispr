import CoreGraphics
import CryptoKit
import EnviousWisprASR
import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprPipeline
import EnviousWisprPostProcessing
import EnviousWisprServices
import Foundation
import Observation

/// #2648 — the state machine behind Transcribe a File.
///
/// **A coordinator rather than a view model, because the job outlives the view.**
/// The founder's requirement is that leaving the page and coming back returns to
/// the same state, and that the sidebar shows a dot while a run is going.
/// A view that owned the state could do neither. `TranscriptCoordinator` is the
/// precedent for a `@MainActor @Observable` coordinator the composition root
/// holds and injects into the environment.
///
/// **Five states, one direction, no re-entry**, plus two terminal side branches:
/// `rejected` from reading, and `stopped` from anywhere after transcribing.
/// `stopped` keeps whatever was produced, because a user who stops a 40-minute
/// import after 30 minutes should not lose the 30.
@MainActor
@Observable
final class FileImportCoordinator {

  // MARK: - Where the user is in the flow

  /// The four steps, in order (#5613; six until v2.6.4).
  ///
  /// The speech model and the cleanup are still chosen before anything runs. Both now sit on
  /// Set up, on their own inner pages (`SetupPage`), so a person who changes nothing presses
  /// one button. The step bar is always visible, and a completed step can be gone back to
  /// while nothing has run.
  enum Step: Int, CaseIterable, Equatable {
    case upload = 1
    case setUp
    case working
    case done

    var titleResource: LocalizedStringResource {
      switch self {
      case .upload:
        return LocalizedStringResource(
          "transcribeFile.step.chooseFile", defaultValue: "Choose a file",
          comment: "Transcribe a File: a step name in the step bar.")
      case .setUp:
        return LocalizedStringResource(
          "transcribeFile.step.setUp", defaultValue: "Set up",
          comment:
            "Transcribe a File: a step name in the step bar. The step where the person checks the choices before the start."
        )
      case .working:
        return LocalizedStringResource(
          "Working", comment: "Transcribe a File: a step name in the step bar.")
      case .done:
        return LocalizedStringResource(
          "Done", comment: "Transcribe a File: a step name in the step bar.")
      }
    }

    var title: String { String(localized: titleResource) }
  }

  private(set) var step: Step = .upload {
    // #5498: observation only. Every writer moves `step` through here, so the attempt
    // summary sees each step without a second state copy.
    didSet {
      journey?.noteStep(from: oldValue, to: step)
      if step == .done, hasDocument { journey?.noteResultAvailable() }
      // A step always opens on its first page, whoever moved it.
      if step != oldValue { setupPage = .overview }
    }
  }

  /// The pages inside Set up (#5613). Held here and not in the view because Done opens the
  /// polish page and the attempt summary times it.
  enum SetupPage: CaseIterable, Equatable, Sendable {
    case overview
    case speechModel
    case polish
  }

  private(set) var setupPage: SetupPage = .overview {
    didSet {
      if setupPage != .polish {
        polishOpenedFromDone = false
        polishRestore = nil
      }
      if setupPage != oldValue {
        speechDraft = setupPage == .speechModel ? fileSpeech : nil
        forgetDownloadPick()
        if setupPage == .polish { journey?.notePolishPageOpened() }
      }
      notePolishPageVisibility()
    }
  }

  /// Change the polish was pressed on Done, so Cancel goes back to the words.
  @ObservationIgnored private var polishOpenedFromDone = false

  /// What Cancel on the AI polish page puts back: the import's choice when the page opened. Held
  /// here because the page stays open while another sidebar page replaces the view.
  @ObservationIgnored private(set) var polishRestore: TranscribeFilePolishRestore?

  /// Only the first call after the page opens counts; the view made again on the way back would
  /// otherwise take the engine the person was only looking at for the earlier choice.
  func notePolishChoiceAtOpen(_ choice: SettingsManager.FileImportPolishChoice) {
    guard setupPage == .polish, polishRestore == nil else { return }
    polishRestore = TranscribeFilePolishRestore(opened: choice)
  }

  /// Opens one of Set up's pages. Refused anywhere else, and while a run is in flight.
  func openSetupPage(_ page: SetupPage) {
    guard step == .setUp, !isRunning else { return }
    setupPage = page
  }

  /// Cancel on a choice page: back to the place that opened it.
  func cancelSetupPage() {
    if setupPage == .polish { journey?.notePolishCancelled() }
    if polishOpenedFromDone, canGo(to: .done) {
      jump(to: .done)
    } else {
      openSetupPage(.overview)
    }
  }

  // MARK: - Attempt summary (#5498)

  /// The attempt in progress, summarised as `file_import_journey` when it ends. Nil until the
  /// screen opens or a file is chosen. Never read by the wizard itself.
  @ObservationIgnored private(set) var journey: FileImportJourney?
  /// Whether Transcribe a File is on screen, from the view's appear and disappear.
  @ObservationIgnored private(set) var isWizardPresented = false

  /// Sends the open attempt (unless nothing happened in it) and forgets it.
  private func closeJourney(_ end: TelemetryService.FileImportJourneySummary.End) {
    defer { journey = nil }
    guard let journey, journey.mayEmit, !journey.isEmpty else { return }
    emitJourneyTelemetry(journey.summary(end: end, now: journeyClock()))
  }

  /// Ends the open attempt when the app really quits. Called from
  /// `applicationWillTerminate`, ahead of its telemetry flush; never from a flush alone,
  /// because an update that is then refused flushes while the app keeps running.
  func flushJourney() { closeJourney(.appExit) }

  /// The screen appeared. Pairs with `noteWizardDismissed()`.
  func noteWizardPresented() {
    isWizardPresented = true
    openJourneyIfNeeded()
    journey?.noteScreenOpened()
    notePolishPageVisibility()
  }

  /// The attempt summary's polish clock runs while the polish page is really on screen.
  private func notePolishPageVisibility() {
    journey?.notePolishPage(
      onScreen: isWizardPresented && step == .setUp && setupPage == .polish, at: journeyClock())
  }

  private func openJourneyIfNeeded() {
    guard journey == nil else { return }
    var attempt = FileImportJourney()
    attempt.mayEmit = usageMetricsOn()
    journey = attempt
  }

  /// Share usage metrics was turned off: the open attempt (if any) is never sent. It stays
  /// open until its normal end, so reopening the screen cannot start a fresh row for the
  /// same file.
  func discardJourneyTelemetry() { journey?.mayEmit = false }

  /// The user pressed the enabled Copy button on Done.
  func noteCopyPressed() { journey?.noteCopyPressed() }

  /// #5613: the finished card appeared, or its Open was pressed.
  func noteFinishedCard(_ event: FileImportJourney.FinishedCard) { journey?.noteFinishedCard(event) }

  /// #5613: the person played the recording on Set up or on Done.
  func notePlayedAudio() { journey?.notePlayedAudio() }

  /// The user changed the import's AI Polish choice on this screen (engine, or back to
  /// following dictation). Called only when the choice really changed.
  func notePolishChoiceChanged() { journey?.notePolishChoiceChanged() }

  /// What the chosen polish engine still needs, from the polish page (nil when nothing does).
  func notePolishReadiness(_ readiness: FileImportPolishReadiness) {
    journey?.notePolishBlock(readiness.telemetryCategory)
  }

  /// The single admission point for every run (first run, a run on a model copy, Clean it
  /// again): freezes the settings, then tells the attempt the pending request was admitted.
  private func admitRun(_ plan: FileRunPlan) -> RunConfiguration {
    let configuration = beginRun(plan)
    journey?.noteAdmitted(followsDictation: polishFollowsDictationNow())
    return configuration
  }

  // The POLISHER this import uses is not held here: the polish page reads and writes
  // `SettingsManager` directly, as the AI Polish page does, because `PipelineSettingsSync`
  // starts and stops the polish runtimes and `SettingsManager` canonicalizes `llmModel` when
  // the provider changes. A per-import polisher copy once sent the previous provider's model id
  // to the new provider and never started its server.
  //
  // The SPEECH model is per file since #5414 (`fileSpeech`): it never writes the dictation
  // setting. When it matches dictation's model the run uses the shared engine; otherwise it
  // runs on a separate copy that this coordinator loads and unloads itself (`runOnCopy`), so
  // no switch through `EngineCoordinator` is needed.

  /// The file the user picked, described. Everything the first two steps show about it
  /// comes from here rather than from a second read.
  private(set) var file: ChosenFile?

  /// The picked file's name, known before the read ends and kept when it fails, so a refusal
  /// can name the file (#5613). Nil when no file was picked.
  private(set) var pickedName: String?

  /// The file's small picture and its sound bars (#5613). In memory only, nil until they are
  /// made, and always about the file in hand.
  private(set) var preview: FilePreview?
  /// Moves only with the file, so a preview that lands after Start is still this file's.
  @ObservationIgnored private var previewSelection = 0

  struct ChosenFile: Equatable, Sendable {
    let name: String
    let seconds: Double
    let byteCount: Int64
    let codec: String
    let sampleRate: Double
    let channelCount: Int
    /// #3147 PR3: the original file's link and identity, read beside the decode. Nil when
    /// either could not be read: the import still saves, as a row with no trusted link.
    var sourceBookmark: Data? = nil
    var sourceFingerprint: String? = nil
    var isSharedMediaCopy = false

    /// "1 hr 12 min · 68.4 MB · AAC · 44.1 kHz · mono"
    var detailLine: String {
      [
        shortDetailLine, codec,
        String(format: "%.1f kHz", locale: .current, sampleRate / 1000),
        FileImportCoordinator.channelsText(channelCount),
      ].joined(separator: " · ")
    }

    /// The length and the size alone, for a narrow page.
    var shortDetailLine: String {
      let size = ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
      return "\(FileImportCoordinator.durationText(seconds)) · \(size)"
    }
  }

  /// "mono", "stereo" or "6 channels", in the file's detail line.
  nonisolated static func channelsText(_ count: Int) -> String {
    switch count {
    case 1:
      return String(
        localized: "mono", comment: "Transcribe a File: a file's audio has one channel.")
    case 2:
      return String(
        localized: "stereo", comment: "Transcribe a File: a file's audio has two channels.")
    default:
      return String(
        localized: "\(String(count)) channels",
        comment: "Transcribe a File: a file's audio channels. %@ is the count, never 1 or 2.")
    }
  }

  /// "1 hr 12 min", "3 min", "48 sec".
  ///
  /// Seconds are cut, not rounded, as the player bar beside this text does: 5.7 seconds is
  /// "5 sec" next to "0:05". From 59.5 seconds on, `wholeMinutes` owns the number.
  ///
  /// `nonisolated` because `ChosenFile.detailLine` is a plain value computation
  /// that has no business hopping to the main actor to format a number.
  nonisolated static func durationText(_ seconds: Double) -> String {
    if seconds.rounded() < 60 {
      let total = max(1, Int(seconds))
      return String(
        localized: "\(total) sec",
        comment:
          "Transcribe a File: a length under a minute. %lld is seconds; sec abbreviates seconds.")
    }
    let minutes = wholeMinutes(seconds)
    if minutes < 60 {
      return String(
        localized: "\(minutes) min",
        comment:
          "Transcribe a File: a length under an hour. %lld is minutes; min abbreviates minutes.")
    }
    return String(
      localized: "\(String(minutes / 60)) hr \(minutes % 60) min",
      comment:
        "Transcribe a File: a length of an hour or more. %@ is hours (hr), %lld minutes (min)."
    )
  }

  /// The file's length in whole minutes, truncated, the one number every "N of M minutes"
  /// on the Working step shares with `durationText` (#2918, cloud review): a 90-second
  /// file is "1 min" long, so its progress counts to 1, never to 2. Zero under a minute.
  nonisolated static func wholeMinutes(_ seconds: Double) -> Int {
    Int(seconds.rounded()) / 60
  }

  /// How long the run is expected to take, for "Ready in about 3 minutes": seconds per audio
  /// minute, per engine, Start to stored History row.
  ///
  /// #5510: the four base paces are ONE measurement basis, the M1 8 GB tune run of
  /// 2026-12-17 (59.8-minute file, polish off; `tune/FIGURES.md`): Parakeet 59.7 s, Cohere
  /// Small 109.1 s, Cohere Large 248.5 s, Whisper 345.3 s. The September Whisper figure of
  /// 6.2 came from an older WhisperKit run and put Large above Whisper; it is retired.
  /// The run is one polish call per speaker section, and the section count is unknown until
  /// the transcript lands (#2817), so polish is one allowance added when a polisher is
  /// selected: `polishAllowance`.
  nonisolated static func secondsPerAudioMinute(for model: SpeechModelID, polishing: Bool)
    -> Double
  {
    let base: Double
    switch model {
    case .parakeet: base = 1.0
    case .cohereSmall: base = 1.8
    case .cohereLarge: base = 4.2
    case .whisper: base = 5.8
    }
    return base + (polishing ? polishAllowance : 0)
  }

  /// #5510: an APPROXIMATE extra seconds per audio minute when a polisher runs. It is
  /// Parakeet's September 2026 polish-on run (3.8 s per audio minute, 4 to 120-minute files)
  /// minus its December polish-off run (1.0), two different samples, so it is an estimate and
  /// not a measured cost; it is the same for every model because polish works on the text.
  nonisolated static let polishAllowance = 2.8

  /// #5414: seconds of audio each model turns into text per second on an M1 Mac with 8 GB,
  /// speech to text only, for "Usually about 3 minutes for this file": the person's own file,
  /// so it stays on the slowest supported Mac and never promises less time than an M1 needs.
  /// The model lists' Time column uses `SpeechModelTable.figures(for:)` (a newer Mac, named in
  /// the note under the list) instead. Measured in the app on 2026-12-17 (#5414 tune run): the
  /// median of five Transcribe a File runs of a 3,586-second meeting, from acceptance to the
  /// start of speaker labelling.
  nonisolated static func transcriptionSpeed(of model: SpeechModelID) -> Double {
    switch model {
    case .parakeet: 142
    case .cohereSmall: 47
    case .cohereLarge: 16.6
    case .whisper: 11.5
    }
  }

  /// How long `model` takes to turn `audioSeconds` of audio into text, nothing else.
  nonisolated static func transcriptionSeconds(audioSeconds: Double, model: SpeechModelID)
    -> Double
  {
    audioSeconds / transcriptionSpeed(of: model)
  }

  func estimateText(model: SpeechModelID, polishing: Bool) -> String {
    guard let file else { return "" }
    return Self.estimateText(audioSeconds: file.seconds, model: model, polishing: polishing)
  }

  nonisolated static func estimateText(audioSeconds: Double, model: SpeechModelID, polishing: Bool)
    -> String
  {
    ImportEstimateWording.text(
      seconds: estimateSeconds(audioSeconds: audioSeconds, model: model, polishing: polishing))
  }

  /// The estimated run time the three estimate sentences are chosen from (#3142).
  nonisolated static func estimateSeconds(
    audioSeconds: Double, model: SpeechModelID, polishing: Bool
  ) -> Double {
    audioSeconds / 60.0 * secondsPerAudioMinute(for: model, polishing: polishing)
  }

  /// The estimate for Clean it again, which transcribes nothing.
  nonisolated static func cleaningSeconds(audioSeconds: Double, polishing: Bool) -> Double {
    polishing ? audioSeconds / 60.0 * polishAllowance : 0
  }

  /// "Ready in about 3 minutes" for the chosen file, or "" before one is chosen. With words in
  /// hand only the cleanup runs again.
  func readyInText(model: SpeechModelID, polishing: Bool) -> String {
    guard let file else { return "" }
    return ImportEstimateWording.readyIn(
      seconds: hasDocument
        ? Self.cleaningSeconds(audioSeconds: file.seconds, polishing: polishing)
        : Self.estimateSeconds(audioSeconds: file.seconds, model: model, polishing: polishing))
  }

  /// #5414: "Usually about 3 minutes for this file", under Transcribing for a model that reports
  /// no progress; "" before a file is chosen.
  func usualTranscriptionText(model: SpeechModelID) -> String {
    guard let file else { return "" }
    let about = ImportEstimateWording.text(
      seconds: Self.transcriptionSeconds(audioSeconds: file.seconds, model: model))
    return String(
      localized: "Usually \(about) for this file",
      comment:
        "Transcribe a File, Working step: under Transcribing when no percentage is known. %@ is an estimate in lowercase, such as about 3 minutes."
    )
  }

  // MARK: - What the screen is showing

  enum State: Equatable {
    case idle
    case reading(fileName: String)
    case ready(fileName: String, seconds: Double)
    case transcribing(fileName: String)
    /// The case alone, for "did the STEP change" (#2918): `.polishing` counts move every
    /// section and are not a step change.
    var stepKey: String {
      switch self {
      case .idle: return "idle"
      case .reading: return "reading"
      case .ready: return "ready"
      case .transcribing: return "transcribing"
      case .polishing: return "polishing"
      case .finished: return "finished"
      case .rejected: return "rejected"
      case .stopped: return "stopped"
      }
    }
    /// `done` parts of `total` have finished.
    ///
    /// **These numbers ARE user-facing (#2772 finding 14, kept by #2817).** The comment here
    /// used to say the opposite — "the user never sees these numbers as chunks" — and the
    /// Working step was built to that rule. Founder, on that version: "the clean up was
    /// supposed to show # of chunks and it processing each chunk, not pasting the finished
    /// polished work in real-time." The Working card reads them as "Cleaning section N of M"
    /// (`WorkingStepModel`).
    case polishing(done: Int, total: Int)
    case finished
    case rejected(FileImportRejection)
    case stopped
  }

  /// Why a file never started. Each one is a sentence a person can act on.
  enum FileImportRejection: Equatable, Sendable {
    case cannotRead
    case noAudio
    case noSpeechFound
    case engineBusy(SharedEngineHolder)
    /// The engine chosen on the speech model page is not downloaded.
    case engineNotInstalled
    /// It is installed but did not come up. The next Start retries.
    case engineNotReady
    /// Installed, but automatic loads stopped and Engine Settings must grant Try Again.
    case engineRequiresExplicitRetry
    /// The bundled cleanup engine is installed but did not start. The words are already
    /// transcribed and saved; only the cleanup is refused, and Clean it again retries it.
    case polisherNotReady
    case failed(String)
  }

  /// One part of the document, as the reader sees it.
  struct Part: Equatable, Identifiable, Sendable {
    let id: Int
    /// The words as they stand now: polished if polish landed, deterministic
    /// otherwise.
    var text: String
    /// True when this part is showing unpolished text. Marked in the document
    /// rather than hidden: thirteen good parts and one raw part is a good
    /// outcome, and hiding the raw one is the failure.
    var isUnpolished: Bool
    /// Whether a polisher actually produced these words (#2772 finding 12).
    ///
    /// **Not the inverse of `isUnpolished`.** That one asks whether this passage is SHOWING
    /// raw text and drives the note beneath it; this asks whether any polish ran at all, and
    /// drives the credit on the header. A document with no parts has neither, and the credit
    /// must not name an engine for work that never happened.
    var wasPolished: Bool = false
    /// Whether the polisher was actually asked for this part (#3069), as opposed to a
    /// deliberate bypass (no provider chosen, input too short, a silent skip). `wasPolished
    /// == false` alone cannot tell a failed attempt from a bypass nobody asked for; this can.
    var polishWasAttempted: Bool = true
    /// The speaker turn this piece belongs to (#2851 follow-up), nil on a document with no
    /// turns. Several pieces share one id when a long turn was split.
    var turnID: String? = nil
    /// The raw text that followed this piece inside its turn (a long turn cut into several
    /// pieces), so the turn is rebuilt without an invented separator. "" otherwise.
    var trailingGap: String = ""
    /// #4353 D9: the cloud setup this part's polish met, with the model it asked for.
    var cloudSetup: CloudPolishSetupOutcome? = nil
  }

  /// #4353 D9: the ONE cloud setup notice for the document on screen, from its own parts, so
  /// it lives and dies with them (a new file, Start over and Clean it again clear the parts;
  /// a late part from an older run never lands, `append` refuses it). A model the provider
  /// refused is named first, in part order, because it is the one the person must replace;
  /// otherwise the first part that found no model chosen. Never rewrites any part's words.
  var cloudSetupNotice: CloudPolishSetupOutcome? { Self.cloudSetupNotice(for: parts) }

  static func cloudSetupNotice(for parts: [Part]) -> CloudPolishSetupOutcome? {
    let outcomes = parts.compactMap(\.cloudSetup)
    return outcomes.first {
      if case .modelUnavailable = $0 { return true }
      return false
    } ?? outcomes.first
  }

  private(set) var state: State = .idle {
    // A step change, not a count change: `.polishing(done:total:)` moves with every section
    // and must not restart the step clock (#2918 grounded review).
    didSet { if state.stepKey != oldValue.stepKey { markStepStart() } }
  }
  private(set) var parts: [Part] = []

  /// A sentence about the last Save, or nil. Shown on Done, beside the buttons.
  ///
  /// **A failed save has to be LOUD**, because the next thing the user does is
  /// press New transcription, which clears the only copy of the document. A
  /// discarded write error — a full disk, a removed volume, a folder they cannot
  /// write to — meant they threw the words away believing they were on disk.
  /// Found by Codex.
  private(set) var saveMessage: String?

  func noteSaveSucceeded(fileName: String) {
    journey?.noteSaved(fileName: fileName)
    saveMessage = String(
      localized: "Saved to \(fileName).",
      comment: "Transcribe a File: the transcript was saved. %@ is the file name.")
  }

  /// Forgets the last save outcome. Called wherever the document is replaced or
  /// regenerated, because a stale "Saved to Meeting.txt" over words that have
  /// never been saved is the exact belief that makes a user press New
  /// transcription and lose them. Found by Codex.
  private func forgetSaveOutcome() {
    saveMessage = nil
    saveFailureDetail = nil
  }

  func noteSaveFailed(_ error: any Error) {
    saveMessage = String(
      localized: "That file couldn't be saved. Your words are still here. Try another place.",
      comment: "Transcribe a File: saving the transcript failed.")
    saveFailureDetail = String(describing: error)
  }

  /// Surfaces an actionable subtitle-export message (for example "Try exporting Original.") instead
  /// of the generic disk-write banner (#5044).
  func noteSubtitleSaveFailed(message: String) {
    saveMessage = message
    saveFailureDetail = message
  }

  /// The underlying failure, for the log. Never shown: the sentence above is
  /// what the user reads.
  private(set) var saveFailureDetail: String?

  /// What the Working step's phase label says. The words describe the JOB, never
  /// the mechanism: the user is never told about parts or chunks.
  private(set) var phase: String = "" {
    didSet { if phase != oldValue { markStepStart() } }
  }

  // MARK: - Progress the Working card can draw (#2918)

  /// How far transcription is, 0...1, from the engine's own report (Whisper: the max
  /// segment end over the file's length, one tick per finished window; Parakeet: its chunk
  /// stream), or nil before the first tick and outside the transcribing step. Only ever moves
  /// up within a run (windows finish out of order); reset where the run's other per-run
  /// fields reset.
  private(set) var transcribingFraction: Double?

  /// When the step the card shows started: refreshed whenever `state`, `phase` or
  /// `speakerStepState` changes. The card shows the elapsed seconds beside a step that has no
  /// honest fraction, so a 36-second speaker pass reads as work, not a hang.
  private(set) var stepStartedAt = Date()

  private func markStepStart() { stepStartedAt = Date() }

  /// The Working page's title, with the lowest time left this run has shown. Kept here and not
  /// in the page, so that leaving the page and coming back cannot raise it (#5613).
  var workingTitle = WorkingTitle()

  /// This run is Clean it again: the words were there when it started.
  private(set) var isCleaningAgain = false

  /// The document on screen is what a Stop left. Not `state == .stopped`: a refused Clean it again
  /// moves the state on, and the document is still the stopped one.
  private(set) var documentWasStopped = false

  /// A tick from the engine for the run `generationAtStart` belongs to. Late ticks from a
  /// stopped run are dropped by the same generation guard every other late arrival takes;
  /// a tick below the current value is dropped (the fraction never decreases); one log line
  /// per whole percent so the UAT reader can see the bar move.
  func noteTranscribing(fraction: Double, generationAtStart: Int) {
    guard generationAtStart == generation, isRunning else { return }
    let clamped = min(max(fraction, 0), 1)
    guard clamped > (transcribingFraction ?? -1) else { return }
    let before = Int((transcribingFraction ?? 0) * 100)
    transcribingFraction = clamped
    if Int(clamped * 100) > before, let seconds = file?.seconds {
      let reached = Int((clamped * seconds).rounded())
      Task {
        await AppLogger.shared.log(
          "[Transcribing] reached=\(reached) of \(Int(seconds.rounded()))",
          level: .info, category: "FileImportCoordinator")
      }
    }
  }

  /// The raw pieces this run cleans, in order: what `placedPassages()` locates in the raw
  /// text for the Marked up view. No longer a screen surface (#2817 replaced the Working
  /// step's queue with one card); read by the tests through `@testable`, so `private(set)`.
  ///
  /// Empty until the split happens, and cleared by `startOver`/`choose` with everything else
  /// belonging to a document.
  private(set) var pendingPieces: [String] = []

  /// Whether a polisher was asked about any of this document's text. False when the run ended
  /// before its cleanup, and when every piece was passed over (three words or fewer, no model
  /// chosen). A piece without an answer counts as asked: a Stop while it is out must not read
  /// as "nothing was sent".
  var polisherWasAsked: Bool {
    parts.count < pendingPieces.count || parts.contains(where: \.polishWasAttempted)
  }

  /// How many words the transcript holds, shown on Done.
  var wordCount: Int { TranscriptSplitter.wordCount(in: rawTranscript) }

  /// The whole raw transcript, kept so a re-polish never re-reads the file.
  private(set) var rawTranscript: String = ""

  /// The configuration the CURRENT document was produced under, held until a new
  /// run starts. `nil` before the first run.
  private(set) var runConfiguration: RunConfiguration?
  /// #3546 §3.7 T1: the receipt of the run that produced the CURRENT document, created at
  /// the same freeze as `runConfiguration`. The engine records into it synchronously at its
  /// vendor boundary, through an observer that captured this receipt object itself, so a
  /// late call from an older run can only write that run's own receipt. Clean it again (no
  /// transcription) keeps it, as it keeps the engine and model that produced the words.
  private(set) var runInferenceReceipt = InferenceReceipt<Bool>()

  /// The bundled local polisher a RUNNING import has pinned, or nil. Read by the
  /// settings sync so a provider switch defers tearing down the server this run
  /// is using, exactly as it already defers for a live dictation.
  ///
  /// **Held separately from `runConfiguration`, which is document metadata and
  /// is RESETTABLE.** Stop returns while the cancelled work still holds the
  /// engine; pressing New transcription in that window cleared the configuration
  /// and with it the pin, so a provider change could tear down a server the work
  /// was still inside. The pin now lives and dies with the physical hold. Found
  /// by Codex.
  ///
  /// #4473: the exact local model the run froze, while its engine is held.
  var pinnedLocalPolishModel: LocalPolishModelID? {
    isEngineHeld ? heldLocalPolishModel : nil
  }

  /// The Ollama model a RUNNING import has frozen, or nil.
  ///
  /// **A different pin from the one above, because it protects a different
  /// thing.** `pinnedLocalPolishModel` stops a bundled server being torn
  /// down; this stops `reconcileOllamaEviction` unloading the WEIGHTS of the
  /// model this run's remaining passages are about to use. That rule's pin check
  /// reads the two dictation drivers' session configs, and an import has no
  /// session config, so its model was unprotected: changing provider mid-import
  /// evicted it, and every later passage paid a reload it could exceed its
  /// polish deadline waiting for, returning raw text. Found by Codex.
  var pinnedOllamaModel: String? {
    isEngineHeld ? heldOllamaModel : nil
  }

  private var heldLocalPolishModel: LocalPolishModelID?
  private var heldOllamaModel: String?

  /// The document as one piece of text, for copy and save.
  /// The document as one piece of text, for Copy and Save.
  ///
  /// **Falls back to the raw transcript, because the screen does.** Stopping
  /// during the FIRST passage leaves no finished parts and a full transcript,
  /// and Done renders those raw words — while Copy put nothing on the clipboard
  /// and Save wrote an empty file over the only copy the user had. Found by
  /// Codex. Reading the same value the page renders is what makes the two unable
  /// to disagree.
  var documentText: String {
    parts.isEmpty ? rawTranscript : FileImportDocumentMath.joinedDocument(parts)
  }

  /// Whether a run is in flight AS THE SCREEN SEES IT. Drives the sidebar dot,
  /// the Stop button and whether the wizard's steps are navigable.
  ///
  /// **Not a resource question.** Stop flips this the instant it is pressed,
  /// deliberately, while the cancelled work is still inside the engine.
  var isRunning: Bool {
    switch state {
    case .transcribing, .polishing: return true
    case .idle, .reading, .ready, .finished, .rejected, .stopped: return false
    }
  }

  /// Whether the run task still PHYSICALLY holds the shared engine.
  ///
  /// **Separate from `isRunning` because Stop separates them**, and every guard
  /// that protects a resource must read this one. `isRunning` goes false at the
  /// press; the claim is held until the cancelled transcription or polish call
  /// actually returns, because a Core ML decode cannot be stopped cooperatively.
  /// In that window a settings change reading `isRunning` would unload the ASR
  /// backend, or tear down the polish server, out from under work still using
  /// it. Found by Codex.
  private(set) var isEngineHeld = false

  // MARK: - Collaborators

  private let decode: @Sendable (URL) async throws -> AudioFileDecoder.Decoded
  /// One picture from a video, or nil (#5613). It never delays or fails the read.
  private let readStill: @Sendable (URL) async -> CGImage?
  /// Returns the words AND the language the engine reported, because the
  /// cleanup chain's language ladder prefers the engine's own answer over
  /// identifying one from the text. Reducing this to a bare `String` discarded
  /// the better source at the only place it existed.
  /// The engine call. The second argument is the run's progress sink (#2918): the engine
  /// reports a 0...1 fraction through it while decoding, and the wiring installs it on the
  /// engine for this call only. The third is the run's inference observation (#3546), passed
  /// with the engine call itself.
  /// The language is the FILE's (nil for Automatic), never dictation's (#5414).
  private let transcribe:
    @MainActor (
      [Float], String?, @escaping @MainActor @Sendable (Double) -> Void, ASRInferenceEntryObserver?
    ) async throws -> ASRResult
  /// The dormant, phase-2 speaker step (#2809). Runs after ASR on the same PCM, bounded
  /// and cancellable — see `run(generationAtStart:)`. Defaults to reporting the models as
  /// unavailable rather than silently doing nothing, so a coordinator built without this
  /// closure fails the same way a real one would if the bundled models were missing.
  private let speakerLabeler: @MainActor ([Float], TimeInterval) async -> SpeakerAnalysis
  /// Shape-only telemetry for the dormant speaker step (#2809): the outcome, the file's
  /// own duration, how long analysis took, and the word-timing coverage ASR reported for
  /// the SAME run — never text, never a file name. No-op default so a coordinator built
  /// without this closure (most tests) simply emits nothing, same as every other
  /// telemetry-shaped closure in this app.
  private let emitSpeakerTelemetry:
    @MainActor (SpeakerAnalysis, TimeInterval, Int, ASRWordTimingCoverage?) -> Void

  /// Shape-only telemetry for the speaker turns (#2810 addendum §3a, #2851): outcome, the
  /// turn count (only meaningful on a successful store), and how many turns kept their raw
  /// words. No-op default, same as every other telemetry-shaped closure in this app.
  private let emitTurnTelemetry:
    @MainActor (TelemetryService.FileImportTurnsOutcome, Int?, Int) -> Void

  /// Shape-only telemetry for a rename attempt, a "Try again" press, and the first time this
  /// screen draws a turn view for a document (#2811, phase 4 of #2807 §3e) — No-op defaults,
  /// same as every other telemetry-shaped closure in this app.
  private let emitRenameTelemetry: @MainActor (TelemetryService.FileImportRenameOutcome) -> Void
  private let emitSpeakerRetryTelemetry:
    @MainActor (TelemetryService.FileImportSpeakerRetryOutcome) -> Void
  private let emitTurnsDisplayedTelemetry: @MainActor () -> Void
  /// Shape-only per-run telemetry (#3069): which engine, whether it and the configured
  /// polisher succeeded. No-op default, same as every other telemetry-shaped closure here.
  private let emitRunTelemetry:
    @MainActor (
      TelemetryService.FileImportRunOutcome, ASRBackendType, ASRModelAttribution?, TimeInterval,
      TelemetryService.FileImportASROutcome?, TelemetryService.FileImportPolishOutcome?,
      LLMProvider?, String?, String?
    ) -> Void
  /// #5498: the attempt summary, and the AI Polish choice the import would use right now.
  /// No-op / neutral defaults, same as every other telemetry-shaped closure here.
  private let emitJourneyTelemetry: @MainActor (TelemetryService.FileImportJourneySummary) -> Void
  private let polishFollowsDictationNow: @MainActor () -> Bool
  private let usageMetricsOn: @MainActor () -> Bool
  private let journeyClock: @MainActor () -> Date
  /// Reports an ASR engine failure to Sentry (#3069), tagged `stage: "file_import"` so it is
  /// filterable separately from dictation's own ASR failures while sharing the SAME
  /// `.asrFailed` category and fingerprint — one engine defect, one Sentry issue, whichever
  /// caller hit it. No-op default, same as every other telemetry-shaped closure here.
  private let captureASRFailure: @MainActor (any Error, ASRBackendType) -> Void
  /// Documents this wizard has already reported as displayed, so a Done step that re-appears
  /// (view mode flip, window re-open) reports each document once per launch, never per draw.
  private var displayedTurnHistoryIDs: Set<UUID> = []

  private let engineAdmission: EngineAdmissionAccess

  /// Stops both engines' pending model-unload timers, and puts the user's
  /// setting back. **Called as a PAIR, by one `defer`.**
  ///
  /// The first version disarmed them in `ensureEngineReady` and re-armed them in
  /// `onEngineReleased`, which only runs once a lease token has been acquired.
  /// Every exit before that — the engine not installed, a warm that did not
  /// take, a Stop landing during the readiness drive, a refusal because
  /// something else holds the claim — left both timers disarmed for the rest of
  /// the session, so the user's model-unload setting silently stopped applying.
  ///
  /// **Two rounds of cloud review found two different halves of this same
  /// bracket left undone**, so it is now one `defer` in one place rather than a
  /// pair of calls that have to be kept in step by remembering.
  private let disarmEngineTimers: @MainActor () -> Void
  private let rearmEngineTimers: @MainActor () -> Void

  /// Drives the SELECTED speech engine to active-and-warm, and says what
  /// happened. The composition root points this at
  /// `EngineCoordinator.ensureSelectedReadyForPress()`, the same authority a
  /// record press uses.
  ///
  /// **A run must not begin until this says ready.** Choosing All Languages
  /// while its model is not downloaded leaves the coordinator's active engine
  /// unchanged, so the import happily transcribed with the fast English engine
  /// while Set up promised the other one. A switch still in flight produced the
  /// same mismatch. Found by Codex.
  ///
  /// Runs BEFORE the claim, deliberately: gate 6b defers an engine switch while
  /// an import holds the engine, so claiming first would make the switch wait
  /// for a run that is itself waiting for the switch.
  ///
  /// #5414: for a file on dictation's own model only; the argument is the file's model, and the
  /// answer is never "ready" for another one. A file on any other model runs on `modelCopies`.
  private let ensureEngineReady: @MainActor (SpeechModelID) async -> EngineReadiness
  /// #3546 Chunk 12: whether the selected engine is the active one. Read under the claim,
  /// before the second readiness drive: a selection changed during the first drive cannot
  /// converge while this import holds the engine (the engine owner defers that switch until
  /// the import releases), so waiting for it would hold the claim forever.
  private let engineSelectionSettled: @MainActor () -> Bool

  /// Mirrors `EngineCoordinator.PressReadiness` without importing it, so this
  /// type keeps knowing nothing about who owns engine switching.
  enum EngineReadiness: Sendable, Equatable {
    case ready
    case notInstalled
    case notReady
    case requiresExplicitRetry
  }

  /// Called once, on the main actor, after a run has physically released the
  /// shared engine. The composition root points it at the existing retry paths.
  let onEngineReleased: @MainActor () -> Void

  /// Where an Ollama polish would send the text, for the model selected NOW.
  ///
  /// **Three answers, and the third one is the point.** `true` proxied to
  /// Ollama's servers, `false` running on this Mac, `nil` the daemon has not
  /// been asked yet — which is the ordinary state after a relaunch, because the
  /// catalog is populated by the AI Polish page and a user who opens Transcribe
  /// a File directly has never been there. Collapsing `nil` into `false` made
  /// the page promise the transcript stays on this Mac while sending it to
  /// Ollama's servers. Found by Codex. A privacy promise may only be made from
  /// a KNOWN answer.
  let polishOllamaLocalityNow: @MainActor () -> Bool?

  /// Asks the daemon, so the answer above stops being `nil`. Called when the
  /// AI polish page appears rather than at launch: it is one local request, and
  /// only this screen needs it.
  let refreshOllamaFacts: @MainActor () async -> Void

  /// What one run is pinned to, captured at Start.
  ///
  /// **Everything that must not drift mid-run reads THIS, never live settings.**
  /// Cloud review found two places that read the live value instead: the page's
  /// privacy line, which would retrospectively claim "nothing is uploaded" over
  /// a cloud-polished document, and the local-engine reconciliation, which would
  /// tear down the very server this run is using.
  struct RunConfiguration: Equatable, Sendable {
    /// Whether the polisher this run froze sends text off the machine.
    let polishIsCloud: Bool
    /// The BUNDLED local polisher this run froze, if any, so the settings sync
    /// can defer tearing its server down until the run releases its claim.
    let localPolishModel: LocalPolishModelID?
    /// The polisher this run was configured with, for the line crediting the
    /// document. Reading LIVE settings there credited whatever was selected
    /// NOW: finishing with EG-1, pressing Change, picking Claude and returning
    /// to Done labelled unchanged EG-1 output as Claude's. Found by Codex.
    let polishProvider: LLMProvider
    /// The LOCAL Ollama model this run froze, if any, so the eviction rule can
    /// leave its weights alone while the run is using them. Nil for every other
    /// provider, for a model Ollama proxies to its own servers (no weights here
    /// to protect), and for one whose location is unknown — an unknown model is
    /// evicted by the existing rule on purpose, and pinning it would defer an
    /// eviction on a guess.
    let ollamaModel: String?
    /// The polish MODEL this run froze, for the History row's provenance. Same reason as
    /// `polishProvider` one field up: the row records what produced THESE words, and a live
    /// read would credit whatever is selected when the write happens (#2772).
    let polishModel: String
    /// The transcription engine this run froze, for the History row. Imports share the
    /// dictation engine (#2772 §3.2), so a live read here would be right today and wrong the
    /// moment the user changes engines between the raw save and the final update.
    let backendType: ASRBackendType
    /// #5414: the speech model of this run, for the Working page and the History row.
    var modelID: SpeechModelID? = nil
    /// #3546 §3.7 T1: the model that engine was serving when this run froze (Start is
    /// refused unless the engine is ready). Frozen for the same reason as `backendType`;
    /// nil means unknown, and telemetry then omits the model.
    var asrModel: ASRModelIdentity? = nil
  }

  /// Freezes the configuration this run uses and returns it. Called once per
  /// run, before the first part — the founder's "one import, one configuration"
  /// call, so a settings change halfway through cannot produce a document
  /// polished two different ways.
  private let beginRun: @MainActor (FileRunPlan) -> RunConfiguration

  /// #5414: what a file needs to run on a model dictation is not using.
  struct ModelCopies {
    /// The exact installed model to load, or nil when it is not installed now.
    let selection: @MainActor (SpeechModelID) async -> ImportedASRSelection?
    let engines: any ImportedASREngines
  }
  private let modelCopies: ModelCopies?
  /// The model dictation uses now.
  private let dictationModel: @MainActor () -> SpeechModelID
  /// Whether an import may run on this model now (installed; nothing is downloaded).
  private let admitsModel: @MainActor (SpeechModelID) async -> Bool

  /// The speech model and language of the chosen file. Starts as dictation's model on Automatic
  /// for every file, and is never written to settings.
  private(set) var fileSpeech: FileSpeechChoice

  /// #5613: the choice being made on the speech model page, nil on every other page. Cancel, a
  /// step and another file all leave that page and so drop it; only `useSpeechDraft` keeps it.
  private var speechDraft: FileSpeechChoice?

  /// What the speech model page and the language list show and change: the draft while that
  /// page is open, the file's own choice everywhere else.
  private(set) var editedSpeech: FileSpeechChoice {
    get { speechDraft ?? fileSpeech }
    set { if speechDraft == nil { fileSpeech = newValue } else { speechDraft = newValue } }
  }

  /// #5414: a model the person pressed Download & use on in this file's list, waiting for its
  /// download. It becomes the page's choice when it is installed, but only while the speech
  /// model page stays open (#5613: Cancel after the press must not change the file later), for
  /// the same file (`generation` is unchanged), and only while no other model was picked since. Never `EngineCoordinator.useAfterDownload`: dictation's
  /// pick is not touched.
  private(set) var downloadPick: SpeechModelID?
  /// "Download & use anyway" was pressed while the file was set to this language: the model may
  /// then land although it does not know it. Any other language makes the yes void.
  private(set) var downloadPickAnyway: String?
  private var downloadPickGeneration: Int?

  /// #5414: what the CURRENT document was transcribed with, frozen at Start. Clean it again
  /// freezes with this, never with the list as it stands now or with dictation's model.
  private var runPlan: FileRunPlan?
  /// #5414: the engine stopped before the end of the file. The text is kept and saved with
  /// this flag; nothing on screen says so.
  private var runIncomplete: ASRIncompleteReason?

  /// #5414: the model and language the current document was (or is being) transcribed with.
  var runSpeech: FileSpeechChoice? { runPlan?.choice }

  /// What Set up shows: the choice behind the words in hand, which cleaning them again keeps, or
  /// the one Start will use. A refused run leaves its plan behind, and the person may have picked
  /// another model since (#5613).
  var setupSpeech: FileSpeechChoice {
    hasDocument || isRunning ? runSpeech ?? fileSpeech : fileSpeech
  }

  /// Whether the file's model may change now: never while a run is in flight.
  var canChangeFileSpeech: Bool { !isRunning }

  /// The model dictation uses now, for the speech model page's "Dictation keeps {model}".
  var dictationModelNow: SpeechModelID { dictationModel() }

  /// #5414: the file's model, picked from the file's own list. Changes only this file.
  func chooseFileModel(_ model: SpeechModelID) {
    guard canChangeFileSpeech else { return }
    editedSpeech.model = model
    forgetDownloadPick()
  }

  /// Use on the speech model page: its model and its language become the file's together.
  func useSpeechDraft() {
    guard let speechDraft, canChangeFileSpeech else { return }
    fileSpeech = speechDraft
    // The person answered the refusal, which may have named a model they just left: the file is
    // ready again and the page stops saying what went wrong.
    if canRetry, let file { state = .ready(fileName: file.name, seconds: file.seconds) }
    openSetupPage(.overview)
  }

  /// #5414: the file's language ("Language of this file"). `nil` is Automatic. English (UK) is
  /// English with British spelling, for this file only.
  func chooseFileLanguage(code: String?, spelling: EnglishSpelling = .american) {
    guard canChangeFileSpeech else { return }
    if let code {
      editedSpeech.language = .locked(code)
      editedSpeech.spelling = spelling
    } else {
      editedSpeech.language = .auto
      editedSpeech.spelling = .american
    }
  }

  /// #5414: "Use anyway": the model the person picked although it does not know the file's
  /// language, with the file's language set to Automatic in the same step.
  func useFileModelAnyway(_ model: SpeechModelID) {
    guard canChangeFileSpeech else { return }
    chooseFileLanguage(code: nil)
    chooseFileModel(model)
  }

  /// #5414: Download & use (or Resume, Try Again) in the file's list. The file keeps its
  /// current model until `noteModelInstalled` sees this one land. `anyway` is "Download & use
  /// anyway": the file's language then changes to Automatic when the model becomes the file's.
  func holdFileModelUntilDownloaded(_ model: SpeechModelID, anyway: String? = nil) {
    guard canChangeFileSpeech, speechDraft != nil else { return }
    downloadPick = model
    downloadPickAnyway = anyway
    downloadPickGeneration = generation
  }

  /// #5414: the person paused `model`'s download, from any screen: a later install no longer
  /// makes it the file's model. The paused line and "anyway" stay; Resume here holds it again.
  func personPausedDownload(_ model: SpeechModelID) {
    if downloadPick == model { downloadPickGeneration = nil }
  }

  /// #5414: a model finished downloading. It becomes the file's model when it is the held pick
  /// for this same file and no run started since. A model that does not know the file's language
  /// (it changed during the download) is not taken without the yes: the file keeps its model.
  func noteModelInstalled(_ model: SpeechModelID) {
    guard downloadPick == model, downloadPickGeneration == generation, canChangeFileSpeech,
      file != nil
    else { return }
    switch SpeechLanguageQuestion.answer(model: model, language: editedSpeech.language, ready: [])
    {
    case .run:
      chooseFileModel(model)
    default:
      if let anyway = downloadPickAnyway, anyway == editedSpeech.languageCode {
        useFileModelAnyway(model)
      } else {
        forgetDownloadPick()
      }
    }
  }

  /// Back to dictation's model on Automatic, for a new file or Start over.
  private func resetFileSpeech() {
    fileSpeech = FileSpeechChoice(model: dictationModel())
    forgetDownloadPick()
  }

  private func forgetDownloadPick() {
    downloadPick = nil
    downloadPickAnyway = nil
    downloadPickGeneration = nil
  }

  /// Brings THIS run's bundled polisher up, and waits for it.
  ///
  /// **Separate from `beginRun`, and the separation is the point.** Freezing stays
  /// synchronous, because `runConfiguration` is the finished document's disclosure and a
  /// test rightly pins that it is set the moment a run starts. Only the WAITING is async.
  ///
  /// Since #2772 the import's bundled polisher can differ from dictation's, so this run may
  /// be the thing that starts it, and a fire-and-forget start loses the race. Live UAT on
  /// 2026-09-10 measured exactly that: `provider=egOne, model=eg-1` requested, then
  /// `EG-1 polish skipped (notReady) after 0.2ms`, then `Local polish server ready` — the
  /// server came up two tenths of a millisecond after the part that needed it, and the user
  /// got raw words with nothing on screen saying why. No test found it; three review rounds
  /// argued about it; one forty-second clip settled it.
  /// Starts the bundled polisher this run froze, and says whether it came up. False is a
  /// refusal of the CLEANUP only, raised after the raw words are safe.
  ///
  /// The Continue gate admits an INSTALLED bundled engine whatever its server is doing and
  /// leaves health to the run (#2772 Live UAT). This is where the run asks. Its answer was
  /// discarded, so an engine that failed to start produced a whole document of raw words
  /// with no refusal anywhere: the polish step reads a missing endpoint as a silent skip.
  /// Found by the cloud review of PR #2786.
  private let prepareLocalPolish: @MainActor (RunConfiguration) async -> Bool

  /// What `prepareLocalPolish` answered for the run in flight. Read at the cleanup's entry,
  /// after the durability gate, so a refused cleanup still leaves the raw words in History.
  private var localPolisherIsReady = true

  /// Runs one part. A closure rather than the concrete `FileImportRunner` for
  /// one reason and it is not style: the property this type exists to hold —
  /// that Stop changes the screen at once while the claim waits for the work to
  /// exit — cannot be tested at all unless a test can make a part take as long
  /// as it likes.
  typealias ProcessParts = @MainActor (
    [String], String?, @MainActor (Int, FileImportRunner.PartOutcome) -> Bool
  ) async throws -> Void
  private let processParts: ProcessParts

  /// Writes this import to History, or throws.
  ///
  /// #2772 finding 11: the approved plan promised imports reach History in three places and
  /// none of it shipped. Founder: "We had agreed when planning this feature that
  /// transcriptions would be saved to history once done."
  ///
  /// Called TWICE per run and deliberately so. Once with the RAW words the moment
  /// transcription lands, before a single part is cleaned, and once with the finished
  /// document. Same id both times, so the second write UPDATES the first rather than
  /// creating a second row — `TranscriptStore` names its file by id.
  ///
  /// A closure rather than the concrete store because this type is tested without a disk,
  /// and because the FAILING case is the one that matters: a raw save that throws must stop
  /// the run before polish, per the approved plan, and a test cannot make a real store fail
  /// on demand.
  ///
  /// #4075 S1: awaited. Once submitted, a save settles with its real outcome even if this run
  /// is stopped or replaced while it waits; see `saveRawToHistory`.
  private let saveToHistory: @MainActor (Transcript) async throws -> Void
  /// Optional combined raw + timing persistence wired by `WisprBootstrapper` so row and
  /// sidecar settle atomically inside one History transaction (#5044).
  private let saveToHistoryWithTiming:
    (@MainActor (Transcript, TranscriptTimingSidecar?) async throws -> Void)?

  /// The SECOND write, which may only ever update. Returns false when the row is no longer
  /// in History, which means the user deleted it while the cleanup ran.
  ///
  /// Separate from `saveToHistory` because they are different operations, not one operation
  /// with a flag: the first CREATES and must be allowed to, the second may not.
  private let updateHistoryRow: @MainActor (Transcript) async throws -> Bool

  /// The import attempt the wizard's document for `rowID` came from (#3147 PR3), so its late
  /// History writes refuse once Transcribe again with replaced the row's text. Nil for a
  /// document this wizard does not hold.
  private func importAttempt(of rowID: UUID) -> UUID? {
    originalHistoryRow?.id == rowID ? originalHistoryRow?.importAttemptID : nil
  }

  /// The speaker-fields write (#2810 addendum §3 E), separate from `updateHistoryRow` because
  /// it merges speaker fields against the row's CURRENT state at call time — never a value
  /// captured earlier — which is what makes it safe against a rename racing this write.
  /// Returns false when the row is no longer in History, same meaning as `updateHistoryRow`.
  /// #3147 PR3: the second argument is the import attempt this document's text came from;
  /// History refuses the write once Transcribe again with replaced that text.
  private let mergeSpeakerFields:
    @MainActor (UUID, UUID?, TranscriptSpeakerAnalysis, [Turn]?) async throws -> Bool

  /// The rename write (#2811, phase 4 of #2807) — a SEPARATE closure from `mergeSpeakerFields`
  /// rather than a widened one, so every existing turn-storage call site (which never renames)
  /// stays untouched. Backed by the SAME `TranscriptCoordinator.mergeSpeakerFields
  /// (explicitRename:)` method underneath (no new coordinator method, per §4's contract
  /// delta) — this coordinator's own rename entry point re-reads the row's current analysis
  /// and turns via `currentHistoryRow` immediately before calling this, never reusing a value
  /// captured when a popover opened. Defaults to a harmless failure so tests that do not
  /// exercise rename need not wire it.
  ///
  /// #4075 S1: awaited. A write already sent settles with its real outcome even if the
  /// rename's caller is cancelled or the visible document is replaced while it waits.
  private let writeExplicitRename:
    @MainActor (UUID, TranscriptSpeakerAnalysis, [Turn]?, (speakerId: String, name: String))
      async throws -> Bool

  /// Whether the import's row is in History RIGHT NOW. Every "saved" answer on this page
  /// goes through it, because a remembered write is not a row: the user can delete the row
  /// from History at any moment after either write, including after a Stop that ends the
  /// run before the cleaned write would have noticed. Found by the cloud review of PR #2786,
  /// the second route to the same defect.
  private let historyRowExists: @MainActor (UUID) -> Bool

  /// The row's CURRENT state, read fresh at call time — never `originalHistoryRow`'s own
  /// cached copy (#2811, phase 4 of #2807). Two callers need this: `savePolishedToHistory`'s
  /// rename-safety fix (carries the live speaker fields forward rather than reverting them to
  /// a stale snapshot) and this coordinator's own rename/retry entry points, which must read
  /// the row's current analysis and turns TOGETHER, atomically, rather than reusing a value
  /// captured earlier (§3 Design correction). Defaults to "no row" so tests that do not
  /// exercise rename/retry need not wire it.
  private let currentHistoryRow: @MainActor (UUID) -> Transcript?

  /// The row this import first wrote, kept whole rather than as an id.
  ///
  /// **Rebuilding it per write was wrong in three ways at once**, all found by Codex: a
  /// fresh `Transcript` takes `Date()` for `createdAt`, so the raw and final writes
  /// disagreed about when the recording happened; a re-polish after the user changed the
  /// shared transcription engine credited an engine that never ran; and there was no record
  /// of what had actually been persisted. Holding the original means every later write is
  /// that row plus the one thing that changed.
  private var originalHistoryRow: Transcript?

  /// The last version that reached the store. `isSavedToHistory` compares it to what is ON
  /// SCREEN, so a Stop after one cleaned part cannot claim the partial document was saved.
  private var savedHistoryRow: Transcript?

  /// ONE identity across the raw save, the final update and any number of re-polishes.
  var historyID: UUID? { originalHistoryRow?.id }

  /// Whether the raw words are in History under `historyID` right now. A re-polish arriving
  /// without them saves the raw row first: the case a user reaches by re-polishing a document
  /// whose original save failed, and the case where they deleted the row and are asking for
  /// the work again, which writes it anew on purpose.
  private var rawIsSavedToHistory: Bool {
    guard let historyID, savedHistoryRow != nil else { return false }
    return historyRowExists(historyID)
  }

  /// #4075 S1: whether THIS run's raw words reached History, decided once per run and read
  /// by both raw gates (`run` and `polishAll`). Separate from `rawIsSavedToHistory`, which
  /// asks about membership now. A run whose raw save succeeded stays satisfied even if the
  /// user then deletes the row, so its second gate cannot write the row back; only a new
  /// explicit Clean it again run starts fresh and may recreate it. Keyed by the generation
  /// the run started at, so a stale continuation cannot decide a newer run's prerequisite,
  /// and Stop (which moves the generation without starting a run) does not reset it.
  private enum RawHistoryPrerequisite { case notAttempted, satisfied, failed }
  private var rawPrerequisite: (generation: Int, state: RawHistoryPrerequisite) = (
    -1, .notAttempted
  )

  /// Starts a fresh raw prerequisite for the run that begins at `generationAtStart`.
  private func beginRawPrerequisite(generationAtStart: Int) {
    rawPrerequisite = (generationAtStart, .notAttempted)
    requiredWriteFailedGeneration = nil
  }

  /// How one raw gate ended for the run that asked.
  enum RawGateOutcome {
    /// The raw words are in History for this run; speaker analysis and cleaning may go on.
    case holds
    /// This run's raw save failed; the run stops before polish.
    case failed
    /// The run was stopped or replaced, before or while its save waited. Not a failure of
    /// the run on screen, so the caller just leaves.
    case superseded
  }

  /// The one raw gate. At a run's first check an existing saved row satisfies it; otherwise
  /// it makes one inserting raw save. The answer is kept for the rest of that run.
  private func checkRawPrerequisite(generationAtStart: Int) async -> RawGateOutcome {
    guard rawPrerequisite.generation == generationAtStart, generationAtStart == generation,
      !Task.isCancelled
    else { return .superseded }
    switch rawPrerequisite.state {
    case .satisfied: return .holds
    case .failed: return .failed
    case .notAttempted:
      if rawIsSavedToHistory {
        rawPrerequisite.state = .satisfied
        return .holds
      }
      let saved = await saveRawToHistory(generationAtStart: generationAtStart)
      // Recorded only while this run still owns the prerequisite: a newer run has its own.
      if rawPrerequisite.generation == generationAtStart, let saved {
        rawPrerequisite.state = saved ? .satisfied : .failed
      }
      guard generationAtStart == generation, Task.isCancelled == false,
        let saved
      else { return .superseded }
      return saved ? .holds : .failed
    }
  }

  /// Set when the raw save fails. The run stops before polish and the Done screen offers the
  /// raw words with Copy and Retry, per the approved plan's failure table: losing the words
  /// silently is worse than not cleaning them.
  private(set) var historySaveFailure: String?

  #if DEBUG
    /// #4075 S1: runs after a submitted raw save's outcome has been applied (true when it
    /// succeeded), so a test knows the importer handled a late result, not just the store.
    @ObservationIgnored var rawSaveDidSettleForTesting: (@MainActor (Bool) -> Void)?
  #endif

  /// Whether the user deleted this import from History after it was written there.
  ///
  /// Not a failure: nothing went wrong and there is nothing to retry. A separate fact
  /// because the notice that fits it is different, and because reusing the failure field
  /// would put a retry offer under a deletion the user meant. Derived, never remembered:
  /// a flag set by the cleaned write missed every deletion that write did not observe,
  /// which is any deletion followed by a Stop, and any deletion after Done.
  var historyRowWasDeleted: Bool {
    guard let historyID, savedHistoryRow != nil else { return false }
    return !historyRowExists(historyID)
  }

  /// **Generation protects STATE. Terminal completion protects the RESOURCE.**
  /// Neither substitutes for the other, and this coordinator needs both: Stop
  /// changes what the user sees at once and bumps this, so a late part cannot
  /// write into a run the user has already ended — while the claim is released
  /// only from the run task's own `defer`, after the physical work has exited.
  private(set) var generation = 0
  private var runTask: Task<Void, Never>?

  /// The ONE way `generation` moves. The five callers: a new file chosen, a new file
  /// started, Start over, Stop, and Clean it again.
  private func advanceGeneration() {
    generation += 1
    onRunNotice(.superseded)
  }

  /// How a run ended, for whoever tells the person when they are somewhere else (#5613).
  enum RunEnd: Equatable, Sendable {
    /// The words are final and in History.
    case ready
    /// A refusal, or words that History could not take.
    case needsAttention
  }

  enum RunNotice: Equatable, Sendable {
    case ended(RunEnd, fileName: String)
    /// Another file, another run, Start over or Stop: an earlier end is old news.
    case superseded
  }

  /// Hears `ended` once per end, after the run's own History writes settled, so nothing says
  /// "ready" about words that are not saved yet. Stop sends no `ended`: its press is on the page.
  @ObservationIgnored var onRunNotice: @MainActor (RunNotice) -> Void = { _ in }

  private func announceRunEnd(_ end: RunEnd) {
    onRunNotice(.ended(end, fileName: file?.name ?? pickedName ?? ""))
  }

  init(
    decode: @escaping @Sendable (URL) async throws -> AudioFileDecoder.Decoded,
    readStill: @escaping @Sendable (URL) async -> CGImage? = { _ in nil },
    transcribe:
      @escaping @MainActor (
        [Float], String?, @escaping @MainActor @Sendable (Double) -> Void,
        ASRInferenceEntryObserver?
      )
      async throws -> ASRResult,
    speakerLabeler: @escaping @MainActor ([Float], TimeInterval) async -> SpeakerAnalysis = {
      _, _ in .failed(.modelsUnavailable)
    },
    emitSpeakerTelemetry:
      @escaping @MainActor (
        SpeakerAnalysis, TimeInterval, Int, ASRWordTimingCoverage?
      ) -> Void = { _, _, _, _ in },
    emitTurnTelemetry:
      @escaping @MainActor (TelemetryService.FileImportTurnsOutcome, Int?, Int) ->
      Void = { _, _, _ in },
    emitRenameTelemetry: @escaping @MainActor (TelemetryService.FileImportRenameOutcome) -> Void = {
      _ in
    },
    emitSpeakerRetryTelemetry:
      @escaping @MainActor (
        TelemetryService.FileImportSpeakerRetryOutcome
      ) -> Void = { _ in },
    emitTurnsDisplayedTelemetry: @escaping @MainActor () -> Void = {},
    emitRunTelemetry:
      @escaping @MainActor (
        TelemetryService.FileImportRunOutcome, ASRBackendType, ASRModelAttribution?, TimeInterval,
        TelemetryService.FileImportASROutcome?, TelemetryService.FileImportPolishOutcome?,
        LLMProvider?, String?, String?
      ) -> Void = { _, _, _, _, _, _, _, _, _ in },
    captureASRFailure: @escaping @MainActor (any Error, ASRBackendType) -> Void = { _, _ in },
    emitJourneyTelemetry:
      @escaping @MainActor (TelemetryService.FileImportJourneySummary) -> Void = { _ in },
    polishFollowsDictationNow: @escaping @MainActor () -> Bool = { true },
    usageMetricsOn: @escaping @MainActor () -> Bool = { true },
    // Monotonic: seconds since boot, so a clock change cannot bend `polish_seconds`.
    journeyClock: @escaping @MainActor () -> Date = {
      Date(timeIntervalSinceReferenceDate: ProcessInfo.processInfo.systemUptime)
    },
    engineAdmission: EngineAdmissionAccess,
    polishOllamaLocalityNow: @escaping @MainActor () -> Bool? = { false },
    refreshOllamaFacts: @escaping @MainActor () async -> Void = {},
    disarmEngineTimers: @escaping @MainActor () -> Void = {},
    rearmEngineTimers: @escaping @MainActor () -> Void = {},
    engineSelectionSettled: @escaping @MainActor () -> Bool = { true },
    ensureEngineReady: @escaping @MainActor (SpeechModelID) async -> EngineReadiness = { _ in
      .ready
    },
    dictationModel: @escaping @MainActor () -> SpeechModelID = { .parakeet },
    admitsModel: @escaping @MainActor (SpeechModelID) async -> Bool = { _ in true },
    modelCopies: ModelCopies? = nil,
    onEngineReleased: @escaping @MainActor () -> Void = {},
    beginRun: @escaping @MainActor (FileRunPlan) -> RunConfiguration,
    // True is "nothing to prepare", which is what a coordinator with no bundled polisher has.
    prepareLocalPolish: @escaping @MainActor (RunConfiguration) async -> Bool = { _ in true },
    // No defaults (#2772): a coordinator built without History closures would report every
    // run as saved, and the general test factory did exactly that. A caller that means to
    // simulate History says so at the call site.
    saveToHistory: @escaping @MainActor (Transcript) async throws -> Void,
    saveToHistoryWithTiming:
      (@MainActor (Transcript, TranscriptTimingSidecar?) async throws -> Void)? = nil,
    updateHistoryRow: @escaping @MainActor (Transcript) async throws -> Bool,
    mergeSpeakerFields:
      @escaping @MainActor (UUID, UUID?, TranscriptSpeakerAnalysis, [Turn]?) async throws -> Bool,
    // Defaulted, unlike the four closures above (#2772's "no defaults" rule protects the
    // MAIN import write path — every new import always calls those four; rename and retry
    // are opt-in UI actions most tests never exercise, so a harmless default here does not
    // risk a silently-wrong "saved" answer the way defaulting the core writes would).
    writeExplicitRename:
      @escaping @MainActor (
        UUID, TranscriptSpeakerAnalysis, [Turn]?, (speakerId: String, name: String)
      ) async throws -> Bool = { _, _, _, _ in false },
    currentHistoryRow: @escaping @MainActor (UUID) -> Transcript? = { _ in nil },
    historyRowExists: @escaping @MainActor (UUID) -> Bool,
    processParts: @escaping ProcessParts
  ) {
    self.polishOllamaLocalityNow = polishOllamaLocalityNow
    self.refreshOllamaFacts = refreshOllamaFacts
    self.ensureEngineReady = ensureEngineReady
    self.dictationModel = dictationModel
    self.admitsModel = admitsModel
    self.modelCopies = modelCopies
    self.fileSpeech = FileSpeechChoice(model: dictationModel())
    self.engineSelectionSettled = engineSelectionSettled
    self.disarmEngineTimers = disarmEngineTimers
    self.rearmEngineTimers = rearmEngineTimers
    self.onEngineReleased = onEngineReleased
    self.decode = decode
    self.readStill = readStill
    self.transcribe = transcribe
    self.speakerLabeler = speakerLabeler
    self.emitSpeakerTelemetry = emitSpeakerTelemetry
    self.emitTurnTelemetry = emitTurnTelemetry
    self.emitRenameTelemetry = emitRenameTelemetry
    self.emitSpeakerRetryTelemetry = emitSpeakerRetryTelemetry
    self.emitTurnsDisplayedTelemetry = emitTurnsDisplayedTelemetry
    self.emitRunTelemetry = emitRunTelemetry
    self.captureASRFailure = captureASRFailure
    self.emitJourneyTelemetry = emitJourneyTelemetry
    self.polishFollowsDictationNow = polishFollowsDictationNow
    self.usageMetricsOn = usageMetricsOn
    self.journeyClock = journeyClock
    self.engineAdmission = engineAdmission
    self.beginRun = beginRun
    self.prepareLocalPolish = prepareLocalPolish
    self.saveToHistory = saveToHistory
    self.saveToHistoryWithTiming = saveToHistoryWithTiming
    self.updateHistoryRow = updateHistoryRow
    self.mergeSpeakerFields = mergeSpeakerFields
    self.writeExplicitRename = writeExplicitRename
    self.currentHistoryRow = currentHistoryRow
    self.historyRowExists = historyRowExists
    self.processParts = processParts
  }

  // MARK: - The user's four actions

  enum ExternalImportBlock: String {
    case running
    case settling
    case fileInHand
    case unsavedDocument
  }

  /// An outside request cannot replace a user's current import or unsaved words.
  /// The explicit picker and drag/drop still let the user replace their own file.
  var externalImportBlock: ExternalImportBlock? {
    if isRunning { return .running }
    if isEngineHeld || isSettlingTurns || hasPendingSettlement || isSettlingRunPersistence
      || restorationPending
    { return .settling }
    if isReadyToRun, !fileHadItsRun { return .fileInHand }
    if case .reading = state { return .fileInHand }
    return hasUnsavedDocument ? .unsavedDocument : nil
  }

  /// The file's run ended with no words. Its audio is kept for another try (#5613), and it
  /// still does not stand in the way of a new Share.
  private var fileHadItsRun: Bool {
    guard case .rejected(let reason) = state else { return false }
    return !FileImportDocumentMath.isAboutTheEngine(reason)
  }

  /// True when some version of this document (raw words, or a cleanup in memory) is not in
  /// History, whichever version the screen shows. The one whole-document save check: an
  /// outside import and New transcription both ask it before replacing the document.
  var hasUnsavedDocument: Bool {
    guard hasDocument else { return false }
    guard savedHistoryRow != nil, let historyID, historyRowExists(historyID),
      let row = currentHistoryRow(historyID), row.text == rawTranscript,
      unsavedRestoredTurns == nil
    else { return true }
    // A stopped labeled import intentionally shows its saved raw turns, even
    // when its earlier cleanup parts are still in memory.
    if documentWasStopped, row.turns != nil, !showsRestoredCleanup { return false }
    // Use the cleanup writer's save check for every finished or materialized
    // version. Equal words alone cannot prove that History saved its credit.
    guard state == .finished || showsRestoredCleanup || !parts.isEmpty else { return false }
    return !historyHoldsDocument
  }

  func chooseSharedMedia(_ claim: SharedMediaTransfer.Claim) -> Bool {
    guard externalImportBlock == nil else { return false }
    choose(url: claim.url, sharedMedia: claim)
    return true
  }

  /// Reads the selected file far enough to confirm it can be transcribed.
  func choose(url: URL) {
    choose(url: url, sharedMedia: nil)
  }

  private func choose(url: URL, sharedMedia: SharedMediaTransfer.Claim?) {
    guard !isRunning else { return }
    // #5498: each pick is its own attempt. The first pick adopts screen visits made before
    // it; a later pick ends the previous one, whether or not that file was ever read.
    if journey?.hasPick == true { closeJourney(.newFile) }
    openJourneyIfNeeded()
    journey?.notePicked(sharedMedia == nil ? .file : .shared)
    parts = []
    retainedCleanup = nil
    unsavedRestoredTurns = nil
    showsRestoredCleanup = false
    restorationPending = false
    rawTranscript = ""
    decodedSamples = []
    // Same reason as `startOver`: a different file must not read as though the LAST
    // file's speaker analysis was about this one (found by second-pass review).
    speakerAnalysis = nil
    // #2811, phase 4: same reason, and the same points `decodedSamples` itself resets — a
    // retained retry from the LAST file must never fire against this one.
    speakerStepState = .notStarted
    transcribingFraction = nil
    retainedAnalysisSamples = []
    retainedWordTimings = nil
    retainedWordTimingCoverage = nil
    retainedSegmentTimings = nil
    retainedTimingSidecar = nil
    currentImportAttemptID = nil
    // Detached from `runTask` (see `run()`), so choosing a new file while a PRIOR
    // file's speaker step is still quietly running in the background must stop it
    // itself, not rely on Stop having already done so.
    speakerStepTask?.cancel()
    // And a run still in flight. Since #2851 nothing runs behind Done, so after Done this
    // is a no-op.
    runTask?.cancel()
    resetSpeakerResult()
    let name = sharedMedia?.displayName ?? url.lastPathComponent
    pickedName = name
    preview = nil
    previewSelection += 1
    let selection = previewSelection
    // Bumped HERE too, not only when a run starts. Picking a second file while
    // the first is still decoding is an ordinary thing to do, and without this
    // both decodes carry the same generation, so whichever finishes last wins —
    // which can be the file the user already replaced.
    advanceGeneration()
    let generationAtStart = generation
    file = nil
    step = .upload
    forgetSaveOutcome()
    // Same rule as `startOver`: a different file is a different row (#2772).
    originalHistoryRow = nil
    // And a different run: the previous document's frozen polisher must not be read
    // against this file before its own `beginRun()`. `startOver()` already clears it;
    // Set up's reads fall back to live Settings on nil (#2885).
    runConfiguration = nil
    runPlan = nil
    runIncomplete = nil
    documentWasStopped = false
    // #5414: every file starts on dictation's model, on Automatic.
    resetFileSpeech()
    documentView = .cleaned
    timesOn = true
    markedUpCache = nil
    markedUpWorker?.task.cancel()
    markedUpWorker = nil
    turnDiffCache = nil
    turnDiffWorker?.task.cancel()
    turnDiffWorker = nil
    savedHistoryRow = nil
    historySaveFailure = nil
    pendingPieces = []
    state = .reading(fileName: name)
    // **Cancelled, not merely ignored.** The generation check discards a stale
    // result AFTER the work is done, which is the right answer to "whose file is
    // this" and no answer at all to "should this still be running". A three-hour
    // recording decodes to about 690 MB of samples; picking a second file while
    // the first is reading left both decodes running and both arrays growing,
    // for a result one of them was always going to throw away. `AudioFileDecoder`
    // already checks cancellation inside its read loop, so this stops it in the
    // middle rather than at the end. Found by Codex.
    decodeTask?.cancel()
    decodeTask = Task { [weak self, sharedMedia] in
      // Cancelling a task does not interrupt an in-flight file read.
      // Retire a staged copy only after every read has unwound.
      defer { withExtendedLifetime(sharedMedia) {} }
      guard let self else { return }
      let keepBookmark = sharedMedia == nil
      // Beside the decode, and outside its `do`: leaving a scope waits for the scope's own
      // child, and a refusal must not wait for a picture (#5613).
      async let still = readStill(url)
      do {
        // #3147 PR3 (Codex r2): the file is identified before AND after the decode; a link is
        // kept only when both agree, so a file replaced mid-decode never gets a trusted link
        // to audio other than the text's. The import itself always proceeds.
        let before = await Self.readSource(url, keepBookmark: keepBookmark)
        guard generationAtStart == generation else { return }
        let decoded = try await decode(url)
        guard generationAtStart == generation else { return }
        let after = await Self.readSource(url, keepBookmark: keepBookmark)
        guard generationAtStart == generation else { return }
        let source: (bookmark: Data?, fingerprint: String?) =
          before.fingerprint != nil && before.fingerprint == after.fingerprint
          ? after : (nil, nil)
        file = ChosenFile(
          name: name, seconds: decoded.seconds, byteCount: decoded.byteCount,
          codec: decoded.codec, sampleRate: decoded.sampleRate,
          channelCount: decoded.channelCount, sourceBookmark: source.bookmark,
          sourceFingerprint: source.fingerprint, isSharedMediaCopy: !keepBookmark)
        state = .ready(fileName: name, seconds: decoded.seconds)
        decodedSamples = decoded.samples
        journey?.noteFileReady(at: journeyClock())
        // #5613: a file that reads well needs no second press to go on.
        step = .setUp
        let levels = await FilePreview.levels(of: decoded.samples)
        guard selection == previewSelection else { return }
        preview = FilePreview(levels: levels, still: nil)
        guard let picture = await still, selection == previewSelection else { return }
        preview = FilePreview(levels: levels, still: picture)
      } catch is CancellationError {
        // Superseded by another file. The newer decode owns the screen.
      } catch {
        guard generationAtStart == generation else { return }
        showRejection(FileImportDocumentMath.rejection(for: error))
      }
    }
  }

  /// The chosen file's bookmark and `ImportedSourceIdentity` fingerprint (#3147 PR3), read off
  /// the main actor. Either is nil when it could not be read; a bookmark without an identity
  /// is not kept, so a row never claims a link nothing can verify.
  nonisolated private static func readSource(
    _ url: URL, keepBookmark: Bool
  ) async -> (bookmark: Data?, fingerprint: String?) {
    guard let identity = try? await ImportedSourceFingerprint.read(url: url) else {
      return (nil, nil)
    }
    guard keepBookmark else { return (nil, identity.fingerprint) }
    guard let bookmark = try? url.bookmarkData(
      options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    else { return (nil, nil) }
    return (bookmark, identity.fingerprint)
  }

  /// Whether there is audio in hand to run, however the screen got here: a file that decoded
  /// cleanly, or one whose run was refused and whose audio is still here.
  var isReadyToRun: Bool {
    if case .ready = state { return true }
    return canRetry
  }

  /// Whether Start can run again without reading the file: any refusal, with the audio still
  /// here. Reading a long recording again is the slowest part, and "no speech found" is often
  /// answered by another speech model, so the audio stays for that too (#5613).
  var canRetry: Bool {
    guard case .rejected = state else { return false }
    return !decodedSamples.isEmpty && file != nil
  }

  /// The audio in hand, for Play on Set up (#5613); nil once it is released.
  var audioInHand: DecodedSamplesPlaybackAudio? {
    decodedSamples.isEmpty ? nil : DecodedSamplesPlaybackAudio(samples: decodedSamples)
  }

  /// Puts the already-decoded file back in hand and starts it again.
  func retry() {
    guard canRetry, let file else { return }
    // Back to the state `start()` requires.
    state = .ready(fileName: file.name, seconds: file.seconds)
    start()
  }

  /// Shows a refusal where it can be READ, which is not always where it was produced: one
  /// raised during a run would leave the person on Working, beside a Stop button that does
  /// nothing because `isRunning` is already false. Found by Codex.
  ///
  /// `settlesHistoryFirst` is for the one refusal whose History writes are still to come: that
  /// caller announces the end itself, after them.
  private func showRejection(_ reason: FileImportRejection, settlesHistoryFirst: Bool = false) {
    journey?.noteRefusal(reason.telemetryCategory)
    state = .rejected(reason)
    problemIsOpen = true
    phase = ""
    // **Placed by what the person would lose.** With a document, Done: refusing "Clean it
    // again" because a dictation is running once sent them to a screen from which the finished
    // transcript could not be copied, saved or retried (found by Codex). With the audio still
    // in hand, Set up: nothing about the file needs redoing. With neither, the step that
    // takes another file.
    step = hasDocument ? .done : canRetry ? .setUp : .upload
    if !settlesHistoryFirst { announceRunEnd(.needsAttention) }
  }

  /// #5613: the pop-up about a refusal is open, or opens when the page is next on screen.
  /// Closing it leaves a line on the page, and that line opens it again.
  private(set) var problemIsOpen = false

  func showProblem() { problemIsOpen = true }
  func closeProblem() { problemIsOpen = false }

  /// Moves forward. Refused once a run is in flight: the choices are frozen for the run, so a
  /// step that could still change them would be lying about what is about to happen.
  func advance() {
    guard !isRunning else { return }
    switch step {
    case .upload: jump(to: .setUp, advancing: true)
    // With a transcript already in hand, Start means POLISH AGAIN: the audio
    // has been read and transcribed, and re-doing either would be slower and
    // would produce the same words.
    case .setUp:
      if hasDocument {
        rePolish()
      } else if canRetry {
        retry()
      } else {
        start()
      }
    case .working, .done: break
    }
  }

  /// Whether there is a document to go back TO. The single fact three of the
  /// rules below turn on.
  var hasDocument: Bool { !rawTranscript.isEmpty }

  /// Whether the Done screen is showing the ORIGINAL words instead of the
  /// cleaned ones.
  ///
  /// **The page promises "Your untouched words are kept
  /// beside this one", and nothing showed them.** Once the first cleaned passage
  /// landed, the raw transcript was in memory and unreachable — no view rendered
  /// it, and Copy and Save exported only the cleaned passages. A promise with no
  /// way to check it is a promise the product does not keep. Found by Codex.
  var documentView: DocumentView = .cleaned

  /// Times on/off for turn-labeled rendering and export (#2811, phase 4 of #2807). A
  /// per-view-session UI toggle, never a persisted preference (plan §2.2 non-goal) —
  /// defaults ON and resets at the same points `documentView` itself resets, matching that
  /// property's own "screen-local, not carried across documents" contract.
  var timesOn = true

  /// Which words the Done screen shows (#2773). Copy, Save and Share follow Cleaned and
  /// Original; the marked-up view has no plain-text form, so it exports the CLEANED text.
  enum DocumentView: Equatable, Sendable {
    case cleaned
    /// The original words with the cleanup marked on them: removed struck through, altered
    /// highlighted, and the counts above. The founder's request: "people can quickly see
    /// that it worked" instead of reading two blobs of prose.
    case markedUp
    case original
  }

  /// What the marked-up view compares the original against: the cleaned parts, then any
  /// passage the cleanup never reached, unchanged. After a Stop, `documentText` holds only
  /// the finished parts, and comparing the whole original against that marked every waiting
  /// passage as REMOVED by a cleanup that never touched it. Found by Codex (chunk review).
  /// Comparison only; Copy, Save and Share still export `documentText`.
  var markedUpInput: MarkedUpInput {
    // With no split in hand (nothing has run) the whole transcript is one untouched passage.
    guard !pendingPieces.isEmpty else {
      return MarkedUpInput(
        passages: [.init(original: rawTranscript, cleaned: nil)], language: engineReportedLanguage)
    }
    return MarkedUpInput(
      passages: placedPassages().map { .init(original: $0.original, cleaned: $0.cleaned) },
      language: engineReportedLanguage)
  }

  /// The placed passages for the current transcript, pieces and parts (the arithmetic lives
  /// on `FileImportDocumentMath`).
  func placedPassages() -> [FileImportDocumentMath.PlacedPassage] {
    FileImportDocumentMath.placedPassages(
      rawTranscript: rawTranscript, pieces: pendingPieces, parts: parts)
  }

  /// The passages, not a joined text: this is read on every redraw as the view's task id and
  /// as the cache key, and the strings inside are the coordinator's own, shared not copied.
  /// Passage by passage because that is how the cleanup ran; one joined block lost the
  /// boundaries and could mark untouched waiting words as removed (second-pass review).
  struct MarkedUpInput: Equatable, Sendable {
    let passages: [WordDiff.Passage]
    /// The engine's language code for the transcript, which decides the case fold (Turkish
    /// has two I's). Part of the key so a re-transcription in another language recomputes.
    let language: String?
  }

  /// The comparison, once `prepareMarkedUp` has run for the current input; nil while it is
  /// still being made or the input moved. Kept while the two texts it was made from stand.
  /// OBSERVED, deliberately: the write lands from `prepareMarkedUp` after an await, never
  /// during a body evaluation, and it is the mutation that replaces the placeholder with the
  /// result. Ignoring it left the view on "Comparing words" until an unrelated redraw. Codex,
  /// round 2.
  private var markedUpCache:
    (input: MarkedUpInput, result: WordDiff.Result, passages: [WordDiff.Result])?
  var markedUp: WordDiff.Result? {
    guard let cached = markedUpCache, cached.input == markedUpInput else { return nil }
    return cached.result
  }

  /// The same comparison, one result per passage in order (#2817 item 5): the fallback
  /// Marked up view draws one `Text` per passage from these, the legend reads `markedUp`.
  /// Computed together with the aggregate by the SAME worker, off the main actor; never
  /// folded in a getter and never cut out of the folded result.
  var markedUpPassages: [WordDiff.Result]? {
    guard let cached = markedUpCache, cached.input == markedUpInput else { return nil }
    return cached.passages
  }

  /// Runs the comparison OFF the main actor. Cleanup-shaped inputs take milliseconds, but the
  /// algorithm is linear in the edit distance too, and two transcripts with nothing in common
  /// took three seconds at the three-hour size; done in a getter that froze the window.
  /// Found by Codex (chunk review). A result for an input that moved while it ran is dropped.
  func prepareMarkedUp() async {
    let input = markedUpInput
    guard markedUp == nil else { return }
    // ONE comparison per input. Leaving the view cancels its task but not the detached work,
    // and coming back before it finished used to start a second; switching back and forth on
    // a large, heavily rewritten transcript piled them up. A worker for a different input is
    // cancelled (its result is dropped; the algorithm itself runs to its end, bounded by the
    // worst case noted on `WordDiff`), and a worker for THIS input is awaited, not repeated.
    // Second-pass review.
    if let inFlight = markedUpWorker, inFlight.input != input {
      inFlight.task.cancel()
      markedUpWorker = nil
    }
    let task: Task<MarkedUpPayload, Never>
    if let inFlight = markedUpWorker {
      task = inFlight.task
    } else {
      task = Task.detached(priority: .userInitiated) {
        let passages = WordDiff.comparePassages(input.passages, language: input.language)
        return MarkedUpPayload(result: WordDiff.fold(passages), passages: passages)
      }
      markedUpWorker = (input, task)
    }
    let payload = await task.value
    guard markedUpInput == input else { return }
    if markedUpWorker?.input == input { markedUpWorker = nil }
    markedUpCache = (input, payload.result, payload.passages)
  }

  /// What one comparison worker produces: the fold the legend reads and the per-passage
  /// results the fallback view draws, from one pass so they cannot disagree.
  struct MarkedUpPayload: Sendable {
    let result: WordDiff.Result
    let passages: [WordDiff.Result]
  }

  @ObservationIgnored private var markedUpWorker:
    (input: MarkedUpInput, task: Task<MarkedUpPayload, Never>)?

  /// Whether the words on screen are the RAW ones: the user asked for them, or there is no
  /// cleaned part to show instead.
  ///
  /// ONE answer to "what is the screen showing", read by the export text, the saved badge and
  /// the view. Each had been answering it on its own, and the badge's copy had only the
  /// second half: after a Stop with one cleaned part and Show original words pressed, the
  /// screen and Copy both had the raw transcript, which was saved, while the badge compared
  /// the partial cleaned document and said it was not. Found by the cloud review of
  /// PR #2786, and the same shape as the credit it fixed earlier: a status about what was
  /// held rather than what was shown.
  var screenShowsRawWords: Bool { documentView == .original || parts.isEmpty }

  /// Whether there is a cleaned version to show beside the original words.
  ///
  /// A labeled document shows and hands over its TURNS, so for it the answer is theirs: after a
  /// Stop during a first cleanup the finished parts are still in memory while every turn on
  /// screen is raw. Read by the version switch, the credit and the sentence that says the
  /// untouched words are kept (#5613).
  var hasCleanedVersion: Bool {
    guard let turns, !turns.isEmpty else { return !parts.isEmpty }
    return turns.contains { $0.processedText != nil }
  }

  /// What Copy and Save hand over, which is always what the screen is showing.
  ///
  /// Turn-labeled documents route through the presenter FIRST (#2811, phase 4 of #2807) —
  /// its own `exportText` returns `nil` for `turns == nil`/empty, which is exactly when this
  /// falls through to the EXISTING selection below, unchanged (plan §9: "each screen keeps
  /// calling its OWN existing fallback UNCHANGED"). Never both: the presenter's fallback for
  /// `.markedUp` is the CLEANED text, not `markedUpKeptText`, since a turn's own
  /// `processedText` is what cleanup actually produced for that turn.
  var exportText: String {
    if let turns,
      let result = TranscriptDocumentPresenter.exportText(
        turns: turns, rawText: rawTranscript, speakerNames: speakerNames, timesOn: timesOn,
        mode: documentView)
    {
      return result.text
    }
    if screenShowsRawWords { return rawTranscript }
    if documentView == .markedUp { return markedUpKeptText }
    return documentText
  }

  /// Copy/Save/Share titles. The founder's export rule (plan §2.1) is general, not scoped to
  /// turn-labeled documents: `exportText` above already substitutes the CLEANED text for
  /// `.markedUp` on every document, turn-labeled or not, so the label disclosure applies
  /// uniformly too — never gated on `turns != nil`.
  var exportButtonLabels: (copy: String, save: String, share: String) {
    TranscriptDocumentPresenter.exportButtonLabels(mode: documentView)
  }

  /// Immutable snapshot frozen when the user chooses a subtitle format in Wizard Done (#5044).
  struct SubtitleExportSnapshot: Sendable {
    let attemptID: UUID?
    let state: State
    let generation: Int
    let presentationGeneration: Int
    let suggestedName: String?
    let rawText: String
    let cleanedText: String?
    let turns: [Turn]?
    let speakerNames: [String: String]
    let language: String?
    let sidecar: TranscriptTimingSidecar?
    let mode: SubtitleTextMode
    let mediaEndMs: Int?
  }

  /// Bumped when `TranscribeFileView` leaves the screen so an async export started before
  /// closing Settings cannot still write a file or post an error later (#5044).
  @ObservationIgnored private(set) var wizardPresentationGeneration = 0

  func noteWizardDismissed() {
    isWizardPresented = false
    // Leaving the screen is a Cancel for the model being picked (#5613). A download goes on.
    if setupPage == .speechModel { setupPage = .overview }
    notePolishPageVisibility()
    wizardPresentationGeneration &+= 1
  }

  private func verifiedHistoryRow(for id: UUID) -> Transcript? {
    guard let row = currentHistoryRow(id), row.importAttemptID == currentImportAttemptID else {
      return nil
    }
    return row
  }

  private func wizardVerifiedTurnsAndNames() -> (turns: [Turn]?, speakerNames: [String: String]) {
    _ = speakerFieldsRevision
    let verifiedRow = historyID.flatMap { verifiedHistoryRow(for: $0) }
    // The names the page shows, one still on its way to History included: a snapshot with the
    // old name would be refused as an edited document when the new one lands (#5613).
    return (unsavedRestoredTurns ?? verifiedRow?.turns, speakerNames)
  }

  private func wizardSubtitleSelection(turns: [Turn]?) -> (
    mode: SubtitleTextMode, cleanedText: String?
  ) {
    if let turns, !turns.isEmpty {
      // Match `exportText` (`TranscriptDocumentPresenter.exportText`): speaker-turn documents
      // read each turn's cleaned/original words directly and never fall back to raw just because
      // `parts` is empty (for example after polishing the row in History).
      return documentView == .original ? (.original, nil) : (.cleaned, nil)
    }
    if screenShowsRawWords { return (.original, nil) }
    if documentView == .markedUp { return (.cleaned, markedUpKeptText) }
    return (.cleaned, documentText)
  }

  struct SubtitleCapabilityInputs: Sendable {
    let rawText: String
    let cleanedText: String?
    let turns: [Turn]?
    let speakerNames: [String: String]
    let language: String?
    let sidecar: TranscriptTimingSidecar?
    let mode: SubtitleTextMode
  }

  struct SubtitleCapabilitiesCacheKey: Equatable, Sendable {
    let hasDocument: Bool
    let attemptID: UUID?
    let generation: Int
    let stateKey: String
    let speakerStepFinished: Bool
    let documentView: DocumentView
    let subtitleMode: SubtitleTextMode
    let language: String?
    let sidecarAttemptID: UUID?
    let turns: [Turn]?
    let speakerNames: [String: String]
  }

  var subtitleCapabilitiesCacheKey: SubtitleCapabilitiesCacheKey {
    let verified = wizardVerifiedTurnsAndNames()
    let selection = wizardSubtitleSelection(turns: verified.turns)
    return SubtitleCapabilitiesCacheKey(
      hasDocument: hasDocument,
      attemptID: currentImportAttemptID,
      generation: generation,
      stateKey: state.stepKey,
      speakerStepFinished: speakerStepState == .finished,
      documentView: documentView,
      subtitleMode: selection.mode,
      language: engineReportedLanguage,
      sidecarAttemptID: retainedTimingSidecar?.attemptID,
      turns: verified.turns,
      speakerNames: verified.speakerNames)
  }

  func makeSubtitleCapabilityInputs() -> SubtitleCapabilityInputs? {
    guard hasDocument else { return nil }
    let verified = wizardVerifiedTurnsAndNames()
    let selection = wizardSubtitleSelection(turns: verified.turns)
    return SubtitleCapabilityInputs(
      rawText: rawTranscript, cleanedText: selection.cleanedText, turns: verified.turns,
      speakerNames: verified.speakerNames, language: engineReportedLanguage,
      sidecar: retainedTimingSidecar, mode: selection.mode)
  }

  /// Lightweight subtitle eligibility for tests and direct callers; Wizard Done computes via
  /// `makeSubtitleCapabilityInputs()` off the main actor.
  var subtitleCapabilities: SubtitleCapabilities {
    guard let inputs = makeSubtitleCapabilityInputs() else { return .unavailable }
    return SubtitleExporter.documentCapabilities(
      rawText: inputs.rawText, cleanedText: inputs.cleanedText, turns: inputs.turns,
      speakerNames: inputs.speakerNames, language: inputs.language, sidecar: inputs.sidecar,
      mode: inputs.mode)
  }

  func makeSubtitleExportSnapshot() -> SubtitleExportSnapshot? {
    guard hasDocument else { return nil }
    let verified = wizardVerifiedTurnsAndNames()
    let selection = wizardSubtitleSelection(turns: verified.turns)
    let durationMs = file.map { Int(($0.seconds * 1000.0).rounded()) }
    return SubtitleExportSnapshot(
      attemptID: currentImportAttemptID,
      state: state,
      generation: generation,
      presentationGeneration: wizardPresentationGeneration,
      suggestedName: file?.name,
      rawText: rawTranscript,
      cleanedText: selection.cleanedText,
      turns: verified.turns,
      speakerNames: verified.speakerNames,
      language: engineReportedLanguage,
      sidecar: retainedTimingSidecar,
      mode: selection.mode,
      mediaEndMs: durationMs)
  }

  enum SubtitleSnapshotPublishState: Equatable, Sendable {
    case current
    case editedInPlace
    case dismissedOrReplaced
  }

  func subtitleSnapshotPublishState(_ snapshot: SubtitleExportSnapshot)
    -> SubtitleSnapshotPublishState
  {
    guard hasDocument,
      currentImportAttemptID == snapshot.attemptID,
      wizardPresentationGeneration == snapshot.presentationGeneration
    else { return .dismissedOrReplaced }
    let verified = wizardVerifiedTurnsAndNames()
    let selection = wizardSubtitleSelection(turns: verified.turns)
    let settledOnDone: Bool =
      switch state {
      case .finished, .stopped, .rejected: true
      case .idle, .reading, .ready, .transcribing, .polishing: false
      }
    let matches =
      settledOnDone
      && state == snapshot.state
      && generation == snapshot.generation
      && rawTranscript.utf8.elementsEqual(snapshot.rawText.utf8)
      && selection.mode == snapshot.mode
      && selection.cleanedText == snapshot.cleanedText
      && verified.speakerNames == snapshot.speakerNames
      && verified.turns == snapshot.turns
      && retainedTimingSidecar == snapshot.sidecar
    return matches ? .current : .editedInPlace
  }

  func isCurrentSubtitleSnapshot(_ snapshot: SubtitleExportSnapshot) -> Bool {
    subtitleSnapshotPublishState(snapshot) == .current
  }

  /// What the marked-up view presents as KEPT: the cleaned passages, then every passage the
  /// cleanup never reached, unchanged. After a Stop that is more than `documentText`, which
  /// holds only the finished passages, and an export that dropped the visible tail would
  /// hand over less than the screen shows. Found by the cloud review of PR #2799. On a
  /// finished run the two are the same text.
  var markedUpKeptText: String {
    // The cleaned passages as `documentText` joins them, then the untouched passages as the
    // TRANSCRIPT has them: each recovered original begins with the whitespace that preceded
    // it, so nothing is invented between them. Joining the split's pieces with a blank line
    // changed a single space or tab into a paragraph break. Found by the cloud review.
    let cleaned = FileImportDocumentMath.joinedDocument(parts)
    let untouched = markedUpInput.passages.dropFirst(parts.count).map(\.original).joined()
    return cleaned + untouched
  }

  /// Where Back goes: the step before, or the words when there are any (Set up is then a visit
  /// from Done).
  private var backTarget: Step? {
    switch step {
    case .setUp: hasDocument ? .done : .upload
    case .upload, .working, .done: nil
    }
  }

  /// Whether Back is offered right now, so the button is absent rather than
  /// present and inert.
  var canGoBack: Bool { backTarget.map { canGo(to: $0) } ?? false }

  func goBack() {
    guard let backTarget else { return }
    jump(to: backTarget)
  }

  /// Opens the polish page with the finished document intact.
  ///
  /// **Change is a request to choose, not a request to re-run.** It used to
  /// clear every finished passage and immediately re-run the SAME polisher,
  /// which threw the document away to reproduce it. The raw transcript is kept,
  /// so picking a different polisher and pressing Start again costs no re-read
  /// and no second transcription. Found by Codex.
  func choosePolisherAgain() {
    guard hasDocument, !isRunning else { return }
    let fromDone = step == .done
    jump(to: .setUp)
    openSetupPage(.polish)
    polishOpenedFromDone = fromDone && setupPage == .polish
  }

  /// **The ONE answer to "may the user be on this step right now".**
  ///
  /// Read by the step bar's `disabled`, by `jump(to:)`, by `goBack()` and by
  /// where a refusal lands. Three separate movers each had their own rule and
  /// each let the user reach a screen the finished document could not be
  /// reached from: the bar offered Working after a run, Back walked to the file
  /// step where Continue is refused because the state is finished, and a
  /// refusal sent the user to the file step, whose only offer is choosing another
  /// file, which clears the document. Three findings, three rounds, one cause — so
  /// this is the rule, and nothing moves `step` without asking it.
  ///
  /// **The test that decides every case: can the user get back to their words?**
  /// - Parameter advancing: true only for Continue, which is the one mover that
  ///   goes FORWARD through a wizard the user has not finished. Without it this
  ///   predicate answered a narrower question than its name — backward step-bar
  ///   navigation — and `advance()` had to bypass it to work at all, which is
  ///   how a "single authority" ended up with five writers around it. Codex
  ///   round 4 enumerated them from the code and found the claim false.
  func canGo(to target: Step, advancing: Bool = false) -> Bool {
    guard !isRunning, target != step else { return false }
    switch target {
    // Never by navigation: it shows a run in progress, and after one there is
    // none. `start()` and `rePolish()` are the only ways in.
    case .working: return false
    // **The way back to the document, and the reason the others can be strict.**
    case .done: return hasDocument
    // Choosing another file is `startOver()`'s job, because it also has to clear
    // the document. Offering the file step with a document present is what stranded it.
    case .upload: return !hasDocument
    // With a document Set up goes both ways: picking a different polisher and
    // returning to the words is a supported thing to do. Without one, the bar only
    // goes back and Continue is the only way forward, once a file has been read.
    case .setUp:
      guard file != nil else { return false }
      // A Stop before any words released the audio, so there is nothing Start could run.
      if hasDocument || (isReadyToRun && target.rawValue < step.rawValue) { return true }
      // **A retryable file goes forward exactly like a ready one.** Refused for
      // a busy engine, the user goes Back to pick a different one — and could
      // not come forward again, because this asked for `.ready` and a refusal
      // leaves `.rejected`. The audio is decoded and in hand either way, which
      // is the only thing "forward" depends on. Found by Codex.
      guard advancing, isReadyToRun else { return false }
      return target.rawValue == step.rawValue + 1
    }
  }

  /// Takes the user to `target` if `canGo(to:advancing:)` allows it. **The only
  /// navigation writer.** Three writers remain outside it and are exceptions by
  /// construction, not by oversight:
  ///
  /// - `choose(url:)` and `startOver()` RESET to the file step while clearing what
  ///   made it unreachable, so asking a predicate about the state they are in the
  ///   middle of replacing would answer about the old one. `choose(url:)` also opens
  ///   Set up when the read ends well.
  /// - `start()`, `stop()`, `rePolish()` and `polishAll` move the user because
  ///   the WORK moved. They are not navigation and must not be refusable.
  /// - `showRejection(_:)` PLACES the user where a refusal can be read and acted
  ///   on. That destination is chosen by what they would LOSE, not by where they
  ///   asked to go, and on a refusal raised from Set up it is Set up itself —
  ///   which `canGo` refuses by construction, since it never returns true for
  ///   the step you are already on.
  func jump(to target: Step, advancing: Bool = false) {
    guard canGo(to: target, advancing: advancing) else { return }
    if target.rawValue < step.rawValue { journey?.noteBackMove() }
    step = target
  }

  /// Clears everything and returns to an empty first step.
  func startOver() {
    guard !isRunning else { return }
    closeJourney(.startOver)
    decodeTask?.cancel()
    decodeTask = nil
    advanceGeneration()
    file = nil
    pickedName = nil
    preview = nil
    previewSelection += 1
    parts = []
    retainedCleanup = nil
    unsavedRestoredTurns = nil
    showsRestoredCleanup = false
    restorationPending = false
    rawTranscript = ""
    decodedSamples = []
    runConfiguration = nil
    runPlan = nil
    runIncomplete = nil
    documentWasStopped = false
    resetFileSpeech()
    // A different file is a different speaker analysis — the prior file's outcome must
    // not survive to be read against this one (found by second-pass review).
    speakerAnalysis = nil
    // #2811, phase 4: same reason, same reset point as `decodedSamples`.
    speakerStepState = .notStarted
    retainedAnalysisSamples = []
    retainedWordTimings = nil
    retainedWordTimingCoverage = nil
    retainedSegmentTimings = nil
    retainedTimingSidecar = nil
    currentImportAttemptID = nil
    speakerStepTask?.cancel()
    // And a run still in flight. Since #2851 nothing runs behind Done, so after Done this
    // is a no-op.
    runTask?.cancel()
    resetSpeakerResult()
    forgetSaveOutcome()
    // A new file is a NEW History row. Carrying the id forward would make the next import
    // overwrite the last one's words, because the store names its file by id — which is the
    // same property that makes the raw-then-polished pair an update rather than a duplicate.
    originalHistoryRow = nil
    documentView = .cleaned
    timesOn = true
    markedUpCache = nil
    markedUpWorker?.task.cancel()
    markedUpWorker = nil
    turnDiffCache = nil
    turnDiffWorker?.task.cancel()
    turnDiffWorker = nil
    savedHistoryRow = nil
    historySaveFailure = nil
    pendingPieces = []
    state = .idle
    step = .upload
  }

  /// The decoded audio, held between `choose` and `start` so pressing Start does
  /// not read the file a second time.
  private var decodedSamples: [Float] = []

  /// The in-flight read, so replacing or clearing the file can stop it.
  private var decodeTask: Task<Void, Never>?

  /// The speaker step's ANALYZER outcome, held in memory for telemetry and the log
  /// (#2809 addendum §3 B3). This is the in-memory, analyzer-only value — phase 4's UI reads
  /// the STORED outcome instead (via `currentHistoryRow`/`speakerStepState` together), since
  /// several branches downstream of this (missing timings, admission refusal, polisher
  /// unavailable) either downgrade or never touch what gets persisted (§3 Design "failure
  /// authority" correction). Kept for telemetry/log continuity, not read directly by any view.
  private(set) var speakerAnalysis: SpeakerAnalysis?

  /// UI-facing lifecycle signal for the phase-3 speaker/turn-storage pass (#2811 §4 contract
  /// deltas): "is the invisible step currently running," nothing about its outcome. Neither
  /// `speakerAnalysis` (analyzer-only) nor the stored `speakerAnalysis` field alone can
  /// distinguish not-started from in-progress from a `.single` result with nothing to say, so
  /// this is tracked explicitly. Transitions exactly once per run/retry:
  /// `.notStarted` → `.inProgress` → `.finished`, whatever the outcome (success, failure, or
  /// Stop all reach `.finished`); reset to `.notStarted` at the same points `speakerAnalysis`
  /// itself resets.
  enum SpeakerStepState: Equatable, Sendable { case notStarted, inProgress, finished }
  private(set) var speakerStepState: SpeakerStepState = .notStarted {
    didSet { if speakerStepState != oldValue { markStepStart() } }
  }

  /// The ONE line the Done step shows for background speaker work, or nil for none: the
  /// analysis itself. Since #2851 nothing runs behind Done: the speaker step finishes before
  /// the cleanup starts, and the turns are written once, cleaned, at the end.
  var speakerStatusLabel: String? {
    speakerStepState == .inProgress
      ? String(
        localized: "Finding speakers",
        comment: "Transcribe a File, Done step: speaker labels are still being worked out.")
      : nil
  }

  // MARK: - Speaker sections (#2851 follow-up)

  /// What the speaker step hands the cleanup: the analysis to persist, and the turns when
  /// there are any. Nothing is written to History until `finishRun`, so the row never shows
  /// raw labels that a later write replaces (founder 2026-09-13: reveal the transcript once).
  struct SpeakerStepResult: Equatable {
    let analysis: TranscriptSpeakerAnalysis
    let turns: [Turn]?
    /// The telemetry outcome for a result with no turns (single speaker, no timings, all
    /// unknown); nil when there are turns, whose outcome is `.stored` on the final write.
    let terminalOutcome: TelemetryService.FileImportTurnsOutcome?
  }

  /// The speaker step's result for the document being cleaned, awaited by `run` before the
  /// sections are cut. Reset wherever the document is replaced.
  @ObservationIgnored private var pendingSpeakerResult: SpeakerStepResult? {
    didSet {
      speakersFoundForDisplay = Self.speakersFound(in: pendingSpeakerResult?.analysis)
      speakerSpansForDisplay = SpeakerSpan.spans(of: pendingSpeakerResult?.turns)
    }
  }

  /// When each speaker talks, for the Working page's bars (#5613): times and a color index, no
  /// words. Nil until the step has landed labels, and for one voice; cleared with the result.
  private(set) var speakerSpansForDisplay: [SpeakerSpan]?

  struct SpeakerSpan: Equatable, Sendable {
    let startMs: Int
    let endMs: Int
    /// The same index the transcript colors this speaker with.
    let colorIndex: Int

    @MainActor static func spans(of turns: [Turn]?) -> [SpeakerSpan]? {
      guard let turns else { return nil }
      let indices = MeetingAfterPresentation.speakerColorIndices(turns: turns)
      let spans = turns.compactMap { turn -> SpeakerSpan? in
        guard let start = turn.startMs, let end = turn.endMs, end > start,
          let index = indices[turn.speakerId]
        else { return nil }
        return SpeakerSpan(startMs: start, endMs: end, colorIndex: index)
      }
      return spans.isEmpty ? nil : spans
    }
  }

  /// The speaker count the Working page shows (#2918): from the POST-ASSEMBLY result, never
  /// the analyzer's own outcome (`speakerAnalysis` is telemetry-only; assembly downgrades it
  /// when timings are missing or every turn is unknown). Nil until the step has landed a
  /// result with a count, and for a single voice 1; cleared with the result.
  private(set) var speakersFoundForDisplay: Int?

  nonisolated static func speakersFound(in analysis: TranscriptSpeakerAnalysis?) -> Int? {
    switch analysis {
    case .labeled(let count): return count
    case .single: return 1
    case .failed, .unanalyzed, nil: return nil
    }
  }
  /// Rows whose turn outcome has been reported (#4075 S1: by row id, claimed before the
  /// report's log await, and kept). A row's outcome is reported once per launch: a new file
  /// or Start over gets a new row id, and a Stop's settlement finishing beside the run's own
  /// write, or after another file replaced it, finds the row already claimed.
  @ObservationIgnored private var turnsTelemetryReported: Set<UUID> = []

  /// #3903: the last COMPLETED cleanup of this document, kept so a Clean it again that ends
  /// without completing (Stop, a polisher that did not start) puts it back instead of leaving
  /// raw words. The screen, Copy, Save, the saved badge and the header credit all read `parts`
  /// and `runConfiguration`, so restoring those two restores every one of them; History keeps
  /// the cleaned turns because no raw write happens. Captured as a cleanup's turns are
  /// committed (just before that write, with nothing in between, and before the provider
  /// metadata save, so a failed save keeps it), replaced by the next completed cleanup,
  /// cleared with the document (`choose(url:)`, `startOver()`).
  private struct RetainedCleanup {
    let historyID: UUID
    let rawTranscript: String
    /// The turns the cleanup sectioned, before cleaning: a retry that assembled DIFFERENT
    /// turns has nothing here to keep, and writes its new turns raw as before.
    let turnLayout: [Turn]?
    let parts: [Part]
    let pendingPieces: [String]
    let configuration: RunConfiguration?
  }
  @ObservationIgnored private var retainedCleanup: RetainedCleanup?

  /// #3903: the kept cleanup's turns when restoring could not write them to History. `turns`
  /// shows these instead of History's. Cleared by the next run and with the document.
  @ObservationIgnored private var unsavedRestoredTurns: [Turn]?

  /// #3903: the screen shows a restored cleanup, not a stopped run's raw words, so the saved
  /// badge asks whether History holds THAT cleanup. Cleared by the next run and the document.
  @ObservationIgnored private var showsRestoredCleanup = false

  /// #4075 S1: the restored cleanup's History writes have not settled yet, so the saved badge
  /// does not yet claim History holds it. Observed, so the badge redraws when they settle.
  private var restorationPending = false

  /// #4075 S1: the History writes a Stop (or a refused Clean it again) owes the document it
  /// left on screen, run by a retained task so the screen changes at once while the writes
  /// settle on their own. Each new settlement is chained after the previous one. Its body
  /// calls the History closures directly and never waits on a settlement itself, so nothing
  /// it waits on can wait back on it. Same-document work that would write the same row
  /// (Clean it again, a rename, a speaker retry) awaits it first.
  @ObservationIgnored private var settlement: Task<Void, Never>?

  private func installSettlement(_ body: @escaping @MainActor () async -> Void) {
    let previous = settlement
    let task = Task { @MainActor in
      await previous?.value
      await body()
    }
    settlement = task
    Task { @MainActor [weak self] in
      await task.value
      if self?.settlement == task { self?.settlement = nil }
    }
  }

  /// Waits for any installed settlement. Callers revalidate their own identity afterwards.
  private func awaitSettlement() async {
    guard let pending = settlement else { return }
    #if DEBUG
      settlementWaitsForTesting += 1
    #endif
    await pending.value
  }

  /// Whether a Stop's or restoration's History writes are still settling. Read by tests
  /// to wait on the coordinator's own completion rather than on a number of yields.
  var hasPendingSettlement: Bool { settlement != nil }

  #if DEBUG
    /// Waits that reached an installed settlement, so a test knows a caller is held there.
    private(set) var settlementWaitsForTesting = 0
  #endif

  /// #4075 S1: the generation whose required History writes are still settling, so its
  /// finished or refused screen is not yet its final word on History. Read by
  /// `DebugImportDoor` before it claims a run's result. Settled includes a failed write.
  private(set) var persistenceSettlingGeneration: Int?

  var isSettlingRunPersistence: Bool { persistenceSettlingGeneration == generation }

  /// #4075 S1: the generation whose own required History write (its speaker write or its
  /// cleaned update) failed. `DebugImportDoor` reports such a run as not saved even when the
  /// words on screen are, because the run did not persist everything it claims.
  private var requiredWriteFailedGeneration: Int?

  var runRequiredWriteFailed: Bool { requiredWriteFailedGeneration == generation }

  /// Puts the retained cleanup back when it belongs to this document and these turns.
  /// Returns false, changing nothing, when there is none to keep.
  ///
  /// #4075 S1: the screen is restored here, synchronously. The History writes that make the
  /// row describe it again are captured now and run by a retained settlement.
  private func restoreRetainedCleanup() -> Bool {
    guard let kept = retainedCleanup, kept.historyID == historyID,
      kept.rawTranscript == rawTranscript,
      FileImportDocumentMath.sameTurnLayout(kept.turnLayout, pendingSpeakerResult?.turns)
    else { return false }
    parts = kept.parts
    pendingPieces = kept.pendingPieces
    runConfiguration = kept.configuration
    showsRestoredCleanup = true
    guard let historyID else { return true }
    // History is read, not remembered: a Stop between this cleanup's turn write and its final
    // save, a failed save, two cleanups with the same words under different providers, or a
    // deleted row Clean it again wrote back raw all leave History short of this cleanup
    // (Codex diff review, three rounds). Saving then makes it describe the screen again; a
    // row the user deleted and nothing wrote back stays deleted (the update finds no row).
    // The same for the turns, which the labeled screen and Copy read from History: a later
    // cleanup whose turn save failed leaves another generation's turns there (Codex diff
    // review, round 4). The kept cleanup's own final turns are written back when they differ.
    // #4075 S1: both comparisons run when the settlement runs, against History then.
    let turns: (analysis: TranscriptSpeakerAnalysis, final: [Turn])? =
      pendingSpeakerResult.flatMap { result in
        result.turns.map {
          (
            result.analysis,
            FileImportDocumentMath.finalTurns($0, parts: parts, cleanupCompleted: true)
          )
        }
      }
    // Captured whatever History holds now: Clean it again of a deleted row may still have its
    // raw save queued, and that save recreates the row before this settlement's update runs.
    // The update-only write is what decides, after the writes ahead of it (cloud review of
    // PR #4095).
    let polished = polishedCandidate()
    let generationAtRestore = generation
    restorationPending = true
    // The screen and Copy show the kept turns at once; History catches up in the settlement.
    if let turns {
      unsavedRestoredTurns = turns.final
      // `turns` reads through a closure Observation cannot see; this tells the screen.
      speakerFieldsRevision += 1
    }
    // Strong on purpose: the settlement finishes its captured writes whatever happens to
    // the screen that asked for them.
    installSettlement { [self] in
      await settleRestoration(
        historyID: historyID, turns: turns, polished: polished,
        generationAtRestore: generationAtRestore)
      if self.historyID == historyID, generation == generationAtRestore {
        restorationPending = false
      }
    }
    return true
  }

  /// The restoration's writes for its captured row. Document facts land only while that row
  /// is still the document on screen; the screen's own notes only while no newer run began.
  private func settleRestoration(
    historyID: UUID, turns: (analysis: TranscriptSpeakerAnalysis, final: [Turn])?,
    polished: Transcript?, generationAtRestore: Int
  ) async {
    if let turns {
      var held = currentHistoryRow(historyID)?.turns == turns.final
      if !held {
        held =
          (try? await mergeSpeakerFields(
            historyID, importAttempt(of: historyID), turns.analysis, turns.final)) == true
        if held, originalHistoryRow?.id == historyID {
          originalHistoryRow = originalHistoryRow?.mergingSpeakerFields(
            analysis: turns.analysis, turns: turns.final)
        }
      }
      // A failed write keeps the kept turns on screen and Copy, and the saved badge says
      // History does not hold them (second-pass review). A confirmed one hands the screen
      // back to History.
      if held, self.historyID == historyID, generation == generationAtRestore,
        unsavedRestoredTurns == turns.final
      {
        unsavedRestoredTurns = nil
        speakerFieldsRevision += 1
      }
    }
    if let polished,
      (currentHistoryRow(historyID).map { Self.row($0, holds: polished) } ?? false) == false
    {
      await writePolished(polished, historyID: historyID, generationAtWrite: generationAtRestore)
    }
  }

  /// Whether the History row already holds exactly what `savePolishedToHistory` would write
  /// for the document on screen: its derived and polished text, provider and model.
  private var historyHoldsDocument: Bool {
    guard let historyID, let row = currentHistoryRow(historyID) else { return false }
    let polished = parts.contains(where: \.wasPolished)
    return row.processedText == documentText
      && row.polishedText == (polished ? documentText : nil)
      && row.llmProvider == (polished ? runConfiguration?.polishProvider.rawValue : nil)
      && row.llmModel == (polished ? runConfiguration?.polishModel : nil)
  }

  /// Whether `row` already carries `candidate`'s cleaned text and credit.
  private static func row(_ row: Transcript, holds candidate: Transcript) -> Bool {
    row.processedText == candidate.processedText && row.polishedText == candidate.polishedText
      && row.llmProvider == candidate.llmProvider && row.llmModel == candidate.llmModel
  }

  private func resetSpeakerResult() {
    pendingSpeakerResult = nil
  }

  /// The one write of the speaker fields for this document, at the end of the cleanup (or of
  /// a cleanup that could not start). Turns carry their cleaned words; a document with no
  /// turns writes its analysis and its terminal telemetry outcome.
  private func writeSpeakerFields(cleanupOutcome: TelemetryService.FileImportTurnsOutcome) async {
    guard let historyID, let result = pendingSpeakerResult else { return }
    // An ordinary source (a run or a retry) stops submitting once it is stopped, replaced or
    // cancelled; a settlement passes its own `stillOwned` and always finishes.
    let generationAtWrite = generation
    let written = await writeSpeakerFields(
      historyID: historyID, result: result, parts: parts, cleanupOutcome: cleanupOutcome,
      stillOwned: { [self] in
        generation == generationAtWrite && self.historyID == historyID && !Task.isCancelled
      })
    if !written, generation == generationAtWrite {
      requiredWriteFailedGeneration = generationAtWrite
    }
  }

  /// #4075 S1: the same write from inputs captured by its caller, so a Stop's settlement
  /// writes the document it stopped even after another file replaced it.
  /// Returns false only when the write was sent and failed.
  @discardableResult
  private func writeSpeakerFields(
    historyID: UUID, result: SpeakerStepResult, parts: [Part],
    cleanupOutcome: TelemetryService.FileImportTurnsOutcome,
    stillOwned: @escaping @MainActor () -> Bool
  ) async -> Bool {
    let passStart = CFAbsoluteTimeGetCurrent()
    guard let turns = result.turns else {
      let written = await mergeAndReport(
        historyID: historyID, analysis: result.analysis, turns: nil,
        outcome: result.terminalOutcome, turnCount: nil, fallbackTurnCount: 0, passStart: passStart,
        stillOwned: stillOwned)
      if self.historyID == historyID { releaseRetryInputsIfNoLongerRetryable() }
      return written
    }
    // Only a completed cleanup writes cleaned words. A Stop or a refused polisher writes the
    // turns raw and disclosed (second-pass review: a partial write would disagree with the
    // document's own saved status, and could truncate a long turn split into pieces).
    let completed = cleanupOutcome == .stored
    let final = FileImportDocumentMath.finalTurns(
      turns, parts: completed ? parts : [], cleanupCompleted: completed)
    let disclosed = final.filter { !$0.wasPolished }.count
    let written = await mergeAndReport(
      historyID: historyID, analysis: result.analysis, turns: final, outcome: cleanupOutcome,
      turnCount: final.count, fallbackTurnCount: disclosed, passStart: passStart,
      stillOwned: stillOwned)
    // The retry inputs are judged against the WRITTEN row (found by the staging session's
    // test-row read): before this write the row has no analysis and the audio would be kept.
    // #4075 S1: only for the document this write was for; another file's inputs are its own.
    if self.historyID == historyID { releaseRetryInputsIfNoLongerRetryable() }
    return written
  }

  /// Retained PCM for a possible "Try again" (#2811 §3 Design "retained retry state"
  /// correction): a genuinely NEW retention this phase adds, since `releaseDecodedAudio()`
  /// already clears `decodedSamples` immediately after transcription, well before a retry
  /// would exist to need it. Cleared at the points `decodedSamples` itself resets
  /// (`choose(url:)`, `startOver()`), so a stale retry can never fire against a replaced
  /// document, AND as soon as a pass settles on an outcome no retry could change
  /// (`releaseRetryInputsIfNoLongerRetryable`, found by cloud review of PR #2846): this
  /// coordinator lives for the process, and a multi-hour import's buffer is hundreds of
  /// megabytes to hold behind a screen the user has left.
  private var retainedAnalysisSamples: [Float] = []
  private var retainedWordTimings: [ASRWordTiming]?
  private var retainedWordTimingCoverage: ASRWordTimingCoverage?
  /// #3735 §3.10: segment timings from an engine with no word timing, retained and cleared
  /// with the word timings above, for the same reasons.
  private var retainedSegmentTimings: [ASRSegmentTiming]?
  /// Subtitle timing sidecar captured straight from ASR before History save or speaker work,
  /// so an open wizard exports subtitles even after raw History save failure and persists
  /// them on Clean it again retry (#5044).
  private(set) var retainedTimingSidecar: TranscriptTimingSidecar?
  private(set) var currentImportAttemptID: UUID?

  /// Test-facing: whether a "Try again" still has audio to run against.
  var retainsRetryInputs: Bool { !retainedAnalysisSamples.isEmpty }

  /// Whether the retained timing data could ever bind a speaker: `nil` timings, or a
  /// coverage with zero timed entries (a space-free script, #2838), can only reach
  /// `.failed(.noWordTimings)` again however the analyzer segments the audio, since a retry
  /// reruns the analyzer and never the ASR or the timing mapper. A present-but-partial
  /// coverage stays retryable: assembly binds whatever entries ARE timed, and a different
  /// segmentation can bind them differently.
  ///
  /// #3735 §3.10: usable segment timings (at least one timed segment) can bind speakers too,
  /// through the segment path. This one decision gates the retry button and the release of
  /// the retained audio, so the two can never disagree.
  private var retainedTimingsCanBindSpeakers: Bool {
    Self.wordTimingsCanBind(retainedWordTimings, retainedWordTimingCoverage)
      || Self.segmentTimingsCanBind(retainedSegmentTimings)
  }

  static func wordTimingsCanBind(
    _ words: [ASRWordTiming]?, _ coverage: ASRWordTimingCoverage?
  ) -> Bool {
    guard words != nil else { return false }
    if let coverage, coverage.timed == 0 { return false }
    return true
  }

  static func segmentTimingsCanBind(_ segments: [ASRSegmentTiming]?) -> Bool {
    segments?.contains { !$0.range.isEmpty && $0.hasUsableBounds } ?? false
  }

  /// The one reading of "could a retry change this stored outcome", shared by the button
  /// and by the release of the retained audio, so the two can never disagree.
  private func retryCouldChange(_ analysis: TranscriptSpeakerAnalysis?) -> Bool {
    switch analysis {
    case .single, .labeled: return false
    case .failed(.noWordTimings): return retainedTimingsCanBindSpeakers
    case .failed, .unanalyzed, nil: return true
    }
  }

  /// Frees the retained retry inputs once the CURRENT document's stored outcome is one no
  /// retry could change. Reads the stored field, never the in-memory analyzer property, so
  /// a save that threw (row still at its previous retryable outcome) keeps them. A row that
  /// no longer exists is terminal too (cloud review of PR #2846, round 2): a retry has
  /// nothing to write against, and `canRetrySpeakerAnalysis` already reads false for it.
  private func releaseRetryInputsIfNoLongerRetryable() {
    guard let historyID else { return }
    if let current = currentHistoryRow(historyID), retryCouldChange(current.speakerAnalysis) {
      return
    }
    releaseRetryInputs()
  }

  /// Whether this row's turn text is still being worked on, so a raw turn is not yet a
  /// verdict (#2851 §3 D; cloud review of PR #2871, rounds 1 and 4). Enumerated from the
  /// writers of turn text, the six `mergeAndReport` call sites: the visible cleanup and its
  /// per-part alignments run while `isRunning`; the speaker pass (raw persist, then the
  /// alignment it awaits) and a "Try again" retry run while `speakerStepState == .inProgress`,
  /// which their `defer` clears only after that alignment; every other writer is terminal
  /// (`single`, `noWordTimings`, a rejected cleanup's `polisher_not_ready`). Both reads are
  /// observed, so both screens redraw when either ends. The wizard's Done page reads
  /// `isSettlingTurns` for its own document; History asks `isSettlingTurns(of:)` for a row
  /// (round 5: the wizard read `isRunning` alone, the twin of History's round-4 gap). A
  /// further finding on this class would have to name a writer of turn text outside those
  /// six sites, or a third reader of `documentFinished`.
  var isSettlingTurns: Bool { isRunning || speakerStepState == .inProgress }

  func isSettlingTurns(of id: UUID) -> Bool { historyID == id && isSettlingTurns }

  /// History deleted a row (wired from `TranscriptCoordinator.onRowDeleted`). Drops the retry
  /// audio and stops the background speaker pass still aimed at that row (never a visible
  /// run in flight, whose own save already refuses a deleted row; since #2851 nothing runs
  /// behind Done, and an alignment commit re-checks the row exists). A row the user later
  /// resurrects with "Clean it again" comes back without speaker fields and without a
  /// retry: the audio for it is gone, on purpose.
  func noteHistoryRowDeleted(_ id: UUID) {
    guard id == historyID else { return }
    releaseRetryInputs()
    speakerStepTask?.cancel()
  }

  private func releaseRetryInputs() {
    retainedAnalysisSamples = []
    retainedWordTimings = nil
    retainedWordTimingCoverage = nil
    retainedSegmentTimings = nil
  }

  /// Bumped only by a successful `renameSpeaker` (#2811, phase 4 of #2807). `turns`/
  /// `speakerNames` below read through `currentHistoryRow`, a plain closure the `@Observable`
  /// macro cannot see into — so nothing tells a view depending on them to re-render after a
  /// rename lands anywhere else (the wizard's own popover, or History's). Reading this
  /// alongside them inside their own getters gives Observation a real stored-property
  /// dependency to invalidate on. A background turn-storage pass or a retry needs no such
  /// bump: both already flip the genuinely-tracked `speakerStepState`, which a view showing
  /// "Finding speakers" already depends on.
  private(set) var speakerFieldsRevision = 0

  /// The wizard's own document turns, read fresh from the live store on every access — this
  /// coordinator never caches them itself, so a background pass finishing, a retry, or a
  /// rename is always reflected. `nil` under the exact same conditions
  /// `TranscriptDocumentPresenter.render` treats as "nothing turn-shaped to show."
  var turns: [Turn]? {
    _ = speakerFieldsRevision
    guard let historyID else { return nil }
    return unsavedRestoredTurns ?? verifiedHistoryRow(for: historyID)?.turns
  }

  /// `speakerId -> display name` for the current document, read fresh alongside `turns`, with the
  /// names still on their way to History: Copy and Share pressed right after typing a name must
  /// hand over that name.
  var speakerNames: [String: String] {
    _ = speakerFieldsRevision
    guard let historyID, let row = verifiedHistoryRow(for: historyID) else { return [:] }
    var names = row.speakerNames ?? [:]
    for (id, sent) in namesOnTheWay where sent.historyID == historyID { names[id] = sent.name }
    return names
  }

  private struct NameOnTheWay {
    let request = UUID()
    let name: String
    let historyID: UUID?
  }

  /// By speaker id. The write's answer takes a name away again, whether it landed or failed.
  private var namesOnTheWay: [String: NameOnTheWay] = [:]

  /// One turn's original/cleaned pair, computed once per `turnDiffInput` build. Wrapped in a
  /// struct rather than a tuple because a tuple array is neither `Equatable` nor usable as an
  /// `Equatable` cache key.
  struct TurnDiffPair: Equatable, Sendable {
    let id: String
    let original: String
    let cleaned: String
  }

  struct TurnDiffInput: Equatable, Sendable {
    let pairs: [TurnDiffPair]
    let language: String?
  }

  /// The id of both screens' diff task: the input AND whether Marked up is the selected view,
  /// so the per-turn diffs are computed only while something would show them (found by
  /// cloud review, round 7: a long labeled recording opened in Cleaned mode diffed every turn
  /// at user-initiated priority for nothing). Switching to Marked up changes the id and starts
  /// the work then; switching away cancels it.
  struct TurnDiffRequest: Equatable, Sendable {
    let input: TurnDiffInput
    let markedUp: Bool
  }

  /// The current turns' own original/cleaned pairs, mirroring `markedUpInput`'s role but for
  /// per-turn Marked-up rendering (#2811, phase 4 of #2807) — the presenter's `render` never
  /// computes `WordDiff` itself (chunk-1 review), so this is the CALLER-side preparation it
  /// consumes via `diffLookup`.
  var turnDiffInput: TurnDiffInput {
    guard let turns else { return TurnDiffInput(pairs: [], language: engineReportedLanguage) }
    let text = rawTranscript
    let pairs = turns.map { turn -> TurnDiffPair in
      let original = TranscriptDocumentPresenter.slice(text, turn.originalTextRange)
      return TurnDiffPair(id: turn.id, original: original, cleaned: turn.processedText ?? original)
    }
    return TurnDiffInput(pairs: pairs, language: engineReportedLanguage)
  }

  private var turnDiffCache: (input: TurnDiffInput, results: [String: WordDiff.Result])?

  /// `nil` while `prepareTurnDiffs` is still running or the input has moved — same OBSERVED
  /// contract as `markedUp`.
  var turnDiffs: [String: WordDiff.Result]? {
    guard let cached = turnDiffCache, cached.input == turnDiffInput else { return nil }
    return cached.results
  }

  /// Computes every current turn's diff OFF the main actor in ONE batched pass, exactly
  /// mirroring `prepareMarkedUp`'s single-flight, cancel-on-mismatch shape — never per-turn
  /// caching, which would multiply that machinery by the turn count for no benefit, since all
  /// of a document's turns become stale together (a new analysis pass, a retry, or a
  /// `processedText` change replaces the whole array at once).
  func prepareTurnDiffs() async {
    let input = turnDiffInput
    guard turnDiffs == nil, !input.pairs.isEmpty else { return }
    if let inFlight = turnDiffWorker, inFlight.input != input {
      inFlight.task.cancel()
      turnDiffWorker = nil
    }
    let task: Task<[String: WordDiff.Result], Never>
    // A worker that was cancelled (the Done view left mid-batch) returns a PARTIAL dictionary;
    // reusing it would cache that partial result for good, and the missing turns would show
    // unmarked cleaned text forever (found by cloud review, round 6). Only a live worker is
    // shared; a cancelled one is replaced.
    if let inFlight = turnDiffWorker, !inFlight.task.isCancelled {
      task = inFlight.task
    } else {
      task = Task.detached(priority: .userInitiated) {
        var results: [String: WordDiff.Result] = [:]
        for pair in input.pairs {
          // Between compares, never mid-compare: an obsolete document's worker (file
          // replaced, retry changed the turns, Start Over) stops at the next turn instead of
          // diffing every remaining one (found by cloud review, round 4).
          guard !Task.isCancelled else { break }
          results[pair.id] = WordDiff.compare(
            original: pair.original, cleaned: pair.cleaned, language: input.language)
        }
        return results
      }
      turnDiffWorker = (input, task)
    }
    // `Task.detached` is UNSTRUCTURED: cancelling THIS caller (`.task(id:)` on an input change)
    // does not reach the worker by itself, same as `assembleTurnsOrPersistTerminal`'s own
    // assembly task. The handler forwards it; the worker is single-flight per input, so the
    // only caller awaiting it is the one whose input just went stale.
    let result = await withTaskCancellationHandler(
      operation: { await task.value },
      onCancel: { task.cancel() }
    )
    // Released on EVERY return path, cancelled included, so the next visit with the same
    // input starts a fresh worker instead of adopting this one's partial result.
    if turnDiffWorker?.input == input { turnDiffWorker = nil }
    guard !Task.isCancelled, turnDiffInput == input else { return }
    turnDiffCache = (input, result)
  }

  @ObservationIgnored private var turnDiffWorker:
    (input: TurnDiffInput, task: Task<[String: WordDiff.Result], Never>)?

  /// The in-flight speaker step, run detached from `run()`'s own completion — it touches
  /// no ASR engine and must never add its own deadline (20s minimum) to the user-visible
  /// polish latency every import already pays (found by cloud review: awaiting it inline
  /// before polish blocked every successful import on this dormant, invisible limb).
  /// Cancelled by `stop()`/a new `choose()`/`startOver()`, same as `decodeTask`.
  private var speakerStepTask: Task<Void, Never>?

  /// What the engine said this recording's language was, kept so a re-polish
  /// uses the same evidence the first run did rather than falling back to
  /// guessing from the text.
  private var engineReportedLanguage: String?

  /// Runs the import. Claims the shared engine first: a refusal here is a
  /// refusal to start, not a queue.
  func start() {
    guard case .ready(let name, _) = state else { return }
    // #5414: the file's language must be one its model knows. Continue is already off in that
    // case; this is the admission, and it refuses before any run exists.
    let choice = fileSpeech
    guard case .run = SpeechLanguageQuestion.answer(
      model: choice.model, language: choice.language, ready: [])
    else { return }
    // #5498: the press. Admission (or a refusal before it) settles it.
    journey?.noteRequest(.start, at: journeyClock())

    // Refused at the press, not after the warm-up. See `currentHolder`.
    if let holder = engineAdmission.currentHolder() {
      showRejection(.engineBusy(holder))
      return
    }

    advanceGeneration()
    let generationAtStart = generation
    beginRawPrerequisite(generationAtStart: generationAtStart)
    // A refused run left these, and this try can have another model and another polish. Working
    // shows live choices until admission freezes this run's own.
    transcribingFraction = nil
    runPlan = nil
    runConfiguration = nil
    isCleaningAgain = false
    documentWasStopped = false
    step = .working
    // The engine may need switching or warming, which takes long enough to be
    // worth naming rather than showing a bar at 0% with no explanation.
    phase = "Getting the engine ready"
    state = .transcribing(fileName: name)

    // #5414: dictation's own model runs today's shared path; any other model runs on a copy
    // only this run loads. Decided at Start, from the file's model and dictation's model NOW.
    guard choice.model == dictationModel() else {
      runTask = Task { [weak self] in
        await self?.runOnCopy(choice, generationAtStart: generationAtStart)
      }
      return
    }

    runTask = Task { [weak self] in
      guard let self else { return }

      // 1. The engine the user picked, actually active and actually warm.
      let readiness = await ensureEngineReady(choice.model)
      guard generationAtStart == generation else { return }
      switch readiness {
      case .notInstalled:
        showRejection(.engineNotInstalled)
        return
      case .notReady:
        showRejection(.engineNotReady)
        return
      case .requiresExplicitRetry:
        showRejection(.engineRequiresExplicitRetry)
        return
      case .ready: break
      }

      // 2. Only now claim, and only now freeze: the snapshot records the engine
      // that is running, which step 1 has just made true.
      let token: EngineLease.Token
      switch engineAdmission.claim() {
      case .granted(let granted): token = granted
      case .refused(let holder):
        showRejection(.engineBusy(holder))
        return
      }
      isEngineHeld = true
      // **The unload-timer bracket lives INSIDE the claim, and that placement is
      // the fix.** Put around the whole task it also fired on the paths where
      // this run never got the claim — and `ensureEngineReady()` suspends, so
      // another workload can take the lease while it is running. The `defer`
      // then re-armed the timers under SOMEBODY ELSE'S run, which is the same
      // unload it exists to prevent, aimed at a different victim. Found by cloud
      // review, one round after the leak it was fixing.
      //
      // Nothing is lost by disarming later: a timer that fires between the
      // readiness drive and here unloads a model the readiness postcondition has
      // already confirmed, and the re-check below reloads it.
      disarmEngineTimers()
      // **The claim goes back only here**, after the physical work has exited.
      // Releasing where Stop is DECIDED would let a dictation in while a
      // cancelled part was still inside the one-slot polish server.
      defer {
        rearmEngineTimers()
        engineAdmission.release(token)
        finishEngineHold()
      }
      // The timer above could have fired while we were claiming, and the
      // alternative is transcribing on an engine that just unloaded.
      // #3546 A3: asked unconditionally, not only when the engine reads unloaded.
      // An in-session Parakeet upgrade that began before this claim can still
      // read v3 as loaded while it unloads it; the readiness drive waits for that
      // switch to settle, and returns at once when nothing is in flight.
      //
      // **This await is a suspension point a Stop can land in.** For Whisper,
      // readiness hops to the backend actor, so the window is real rather than
      // theoretical. It does not throw on cancellation, so without the guard a
      // stopped run carried on and transcribed. Found by cloud review.
      //
      // A selection the user changed during the first drive is refused, not awaited: its
      // switch is deferred until this claim is released, so waiting here never ends.
      guard engineSelectionSettled() else {
        guard generationAtStart == generation else { return }
        showRejection(.engineNotReady)
        return
      }
      let claimedReadiness = await ensureEngineReady(choice.model)
      guard generationAtStart == generation else { return }
      // And again after it: the user can change engines while the drive waits (for example
      // during an in-session Ultra activation). The engine owner then stops waiting for a
      // switch this claim blocks, and the drive may have readied the old engine; freezing now
      // would record one engine and transcribe on another.
      guard engineSelectionSettled() else {
        showRejection(.engineNotReady)
        return
      }
      guard claimedReadiness == .ready else {
        showRejection(
          claimedReadiness == .requiresExplicitRetry
            ? .engineRequiresExplicitRetry : .engineNotReady)
        return
      }
      // #5414: dictation's model may have changed since Start; this run then no longer matches
      // the engine it would use. Refused, as a changed engine is today.
      guard dictationModel() == choice.model else {
        showRejection(.engineNotReady)
        return
      }

      let plan = FileRunPlan(choice: choice, copy: nil)
      let configuration = admitRun(plan)
      runPlan = plan
      runIncomplete = nil
      runConfiguration = configuration
      runInferenceReceipt = InferenceReceipt<Bool>()
      transcribingFraction = nil
      // Pinned from the SAME freeze, so the pin cannot outlive or predate it.
      heldLocalPolishModel = configuration.localPolishModel
      heldOllamaModel = configuration.ollamaModel
      phase = "Writing down what was said"
      localPolisherIsReady = await prepareLocalPolish(configuration)
      guard generationAtStart == generation else { return }

      await run(generationAtStart: generationAtStart)
    }
  }

  /// #5414: the run of a file whose model is not dictation's. The order keeps one model of each
  /// kind in memory at a time on an 8 GB Mac: admission (nothing downloads) -> claim -> the
  /// exact installed model -> freeze -> load the copy -> decode -> unload the copy -> raw save ->
  /// speakers -> prepare the local polisher -> cleanup. Dictation's engine, its readiness drives
  /// and its selection are never asked or touched, so changing dictation's model while this runs
  /// does not affect it. The claim goes back only after the copy unloaded, on every end.
  private func runOnCopy(_ choice: FileSpeechChoice, generationAtStart: Int) async {
    guard let modelCopies else {
      showRejection(.engineNotInstalled)
      return
    }
    // Nothing downloads: a model that is not installed now is today's "not installed".
    let admitted = await admitsModel(choice.model)
    guard generationAtStart == generation else { return }
    guard admitted else {
      showRejection(.engineNotInstalled)
      return
    }
    let token: EngineLease.Token
    switch engineAdmission.claim() {
    case .granted(let granted): token = granted
    case .refused(let holder):
      showRejection(.engineBusy(holder))
      return
    }
    isEngineHeld = true
    // `run` has unloaded the copy on every path by the time it returns.
    defer {
      engineAdmission.release(token)
      finishEngineHold()
    }
    let selection = await modelCopies.selection(choice.model)
    guard generationAtStart == generation, !Task.isCancelled else { return }
    guard let selection else {
      showRejection(.engineNotInstalled)
      return
    }
    let plan = FileRunPlan(choice: choice, copy: selection)
    let configuration = admitRun(plan)
    runPlan = plan
    runIncomplete = nil
    runConfiguration = configuration
    runInferenceReceipt = InferenceReceipt<Bool>()
    transcribingFraction = nil
    // Pinned from the SAME freeze, so the pin cannot outlive or predate it.
    heldLocalPolishModel = configuration.localPolishModel
    heldOllamaModel = configuration.ollamaModel
    await run(
      generationAtStart: generationAtStart,
      copy: CopyRun(engines: modelCopies.engines, selection: selection))
  }

  /// #5414: the copy a run decodes on, when it is not dictation's model.
  private struct CopyRun {
    let engines: any ImportedASREngines
    let selection: ImportedASRSelection
  }

  /// Stop changes what the user sees at once and keeps whatever is finished.
  /// The claim is not released here — see `start`.
  func stop() {
    // Unconditional, BEFORE the `isRunning` guard (#2810 addendum §2.5 item 4): the
    // background speaker pass can still be running after the visible screen already shows
    // Done, and `choose(url:)`/`startOver()` already cancel it unconditionally in exactly
    // that situation. A direct Stop press must behave the same way. Cancelling a nil or
    // already-finished task is a documented no-op.
    //
    // `runTask` joins it here: it only ever holds a run (`start()`/`rePolish()`), so
    // cancelling it outside a run is a no-op, and inside one it is the point.
    speakerStepTask?.cancel()
    runTask?.cancel()
    guard isRunning else { return }
    journey?.noteStopped()
    advanceGeneration()
    state = .stopped
    documentWasStopped = true
    // **The step moves with the state.** Stopping is an ENDING, so the user
    // lands on Done holding whatever finished, with Copy, Save and New
    // transcription in reach. Leaving `step` on `.working` stranded them on a
    // progress bar that would never move again, beside a Stop button that had
    // already been pressed.
    step = .done
    phase = ""
    transcribingFraction = nil
    // **Released HERE, because the run task can no longer do it.** Every
    // `releaseDecodedAudio()` sits behind the generation guard — deliberately,
    // so a late task cannot erase a file the user has since chosen — and `stop()`
    // bumps the generation, so after a Stop both the late-success and the
    // cancellation path return at that guard and the samples stayed resident for
    // the life of the app. Hundreds of megabytes on the multi-hour recordings
    // this feature advertises. Found by cloud review; introduced by the fix that
    // moved the guard in front of the release.
    //
    // Safe because Stop is terminal for this audio: `start()` requires `.ready`
    // and Stop leaves `.stopped`, `canRetry` requires a rejection, and a re-polish
    // reads `rawTranscript`. Nothing left can want it.
    releaseDecodedAudio()
    // `runTask` and `speakerStepTask` are both already cancelled unconditionally above,
    // before this guard.
    // #3903: a Stop during Clean it again over a completed cleanup keeps that cleanup: the
    // earlier document comes back on screen and History keeps its cleaned turns.
    if restoreRetainedCleanup() {
      let row = historyID?.uuidString ?? "-"
      let count = pendingSpeakerResult?.turns?.count ?? 0
      Task {
        await AppLogger.shared.log(
          "[TurnStorage] outcome=stopped kept=previous_cleanup turns=\(count) row=\(row)",
          level: .info, category: "FileImportCoordinator")
      }
      return
    }
    // #2851 follow-up: the labels found before the Stop are not thrown away. The turns are
    // written raw and disclosed, and that raw labeled document is what Done shows and Copy
    // hands over; `isSavedToHistory` asks about the raw words for a stopped run. On a re-run
    // over a completed cleanup the earlier cleanup stands instead (#3903, above).
    // #4075 S1: captured now and run by a retained settlement, so the write lands for THIS
    // document even if another file is chosen before it settles, and Clean it again on this
    // document waits for it.
    if let result = pendingSpeakerResult, let historyID {
      // Strong on purpose, like the restoration's settlement above.
      installSettlement { [self] in
        await writeSpeakerFields(
          historyID: historyID, result: result, parts: [], cleanupOutcome: .stopped,
          stillOwned: { true })
      }
    }
  }

  /// Re-runs the cleanup under the current settings, from the transcript already
  /// in memory. **The file is never read again**, which is the whole point of
  /// keeping the raw transcript.
  func rePolish() {
    // Refused while a speaker pass is in flight too (second-pass review): a retry replaces
    // `pendingSpeakerResult` when it lands, and a cleanup cut before that would finish
    // against turns it never sectioned.
    guard !rawTranscript.isEmpty, !isRunning, speakerStepState != .inProgress else { return }
    journey?.noteRequest(.repolish, at: journeyClock())

    let token: EngineLease.Token
    switch engineAdmission.claim() {
    case .granted(let granted):
      token = granted
    case .refused(let holder):
      showRejection(.engineBusy(holder))
      return
    }

    // The polisher is frozen afresh (that is what Clean it again is for); the ENGINE stays
    // the one that produced these words. No transcription runs here, and the Working page's
    // Transcription row reads this configuration, so a live freeze would name whatever
    // engine is selected now for a transcript Fast made (#2918, local review). History is
    // unaffected: its row was built once from the first run's freeze (`saveRawToHistory`).
    let transcriptionEngine = runConfiguration?.backendType
    // #5414: frozen with the model and language the words were transcribed with, never the
    // file's list as it stands now and never dictation's.
    let selected = admitRun(runPlan ?? FileRunPlan(choice: fileSpeech, copy: nil))
    let configuration = RunConfiguration(
      polishIsCloud: selected.polishIsCloud,
      localPolishModel: selected.localPolishModel,
      polishProvider: selected.polishProvider,
      ollamaModel: selected.ollamaModel,
      polishModel: selected.polishModel,
      backendType: transcriptionEngine ?? selected.backendType,
      modelID: transcriptionEngine != nil ? runConfiguration?.modelID : selected.modelID,
      // #3546: the engine's model travels with the engine it belongs to.
      asrModel: transcriptionEngine != nil ? runConfiguration?.asrModel : selected.asrModel)
    runConfiguration = configuration
    // Pinned from the SAME freeze, so the pin cannot outlive or predate it.
    heldLocalPolishModel = configuration.localPolishModel
    heldOllamaModel = configuration.ollamaModel

    advanceGeneration()
    let generationAtStart = generation
    beginRawPrerequisite(generationAtStart: generationAtStart)
    isCleaningAgain = true
    documentWasStopped = false
    parts = []
    unsavedRestoredTurns = nil
    showsRestoredCleanup = false
    restorationPending = false
    // The OLD cut must not place the new run's passages while this run is still preparing.
    // Cleared here and set again by `polishAll` from the new split.
    pendingPieces = []
    // The saved words are about to be replaced by different ones.
    forgetSaveOutcome()
    step = .working
    // **An ACTIVE state, not the previous terminal one.** A re-polish left `state` at
    // `.finished` while it awaited `prepareLocalPolish`, so `isRunning` was false during a
    // wait that can take seconds: the sidebar dot stayed dark on a job that was running and
    // Stop could not act on it. The first run has always used `.transcribing` for exactly
    // this window. Found by Codex.
    state = .transcribing(fileName: file?.name ?? "Recording")
    phase = "Preparing cleanup"

    isEngineHeld = true
    runTask = Task { [weak self] in
      defer {
        self?.engineAdmission.release(token)
        self?.finishEngineHold()
      }
      guard let self else { return }
      // #4075 S1: a Stop's writes for this document land before this run writes the row.
      await awaitSettlement()
      guard generationAtStart == generation, Task.isCancelled == false else { return }
      // #2772: wait for THIS run's polisher before asking it to polish anything. The screen
      // is already on Working, so the wait is behind a progress bar rather than in front of
      // a page that still says Set up.
      localPolisherIsReady = await prepareLocalPolish(configuration)
      guard generationAtStart == generation else { return }
      // #2851 follow-up: the SAME sections as the first cleanup, from the turns this
      // document has (the awaited speaker result, or the stored row after a retry); no
      // second speaker pass.
      let turns =
        pendingSpeakerResult?.turns
        ?? historyID.flatMap { verifiedHistoryRow(for: $0)?.turns }
      let cut = FileImportDocumentMath.cleanupPieces(
        turns: turns, rawText: rawTranscript,
        maximumWords: FileImportDocumentMath.partCeiling(configuration))
      // `asrOutcome: nil` — this is "Clean it again," which never re-runs ASR, so the
      // terminal event this produces must not claim an ASR success it did not measure.
      await polishAll(
        cut.pieces, turnIDs: cut.turnIDs, gaps: cut.gaps, generationAtStart: generationAtStart,
        asrOutcome: nil)
    }
  }

  // MARK: - Run telemetry (#3069)

  /// One place `run()`/`polishAll()`/`finishRun()` report a terminal outcome from. Reads
  /// `runConfiguration`/`file` at the call site's own moment (never re-derives them), so a
  /// superseded run's stale values can't leak into a NEWER run's event — callers already gate
  /// on `generationAtStart == generation` before reaching any of these call sites.
  private func reportRunTelemetry(
    outcome: TelemetryService.FileImportRunOutcome,
    asrOutcome: TelemetryService.FileImportASROutcome?,
    polishOutcome: TelemetryService.FileImportPolishOutcome? = nil
  ) {
    guard let file, let configuration = runConfiguration else { return }
    let provider: LLMProvider? =
      configuration.polishProvider == .none ? nil : configuration.polishProvider
    // #3546 §3.7 T1: whether this run's engine really entered a decode, recorded by the
    // engine itself and independent of how the transcription ended.
    let reached = runInferenceReceipt.read() == true
    let model = configuration.asrModel.map {
      ASRModelAttribution(identity: $0, loaded: true, inferenceReached: reached)
    }
    emitRunTelemetry(
      outcome, configuration.backendType, model, file.seconds, asrOutcome, polishOutcome,
      provider, provider == nil ? nil : configuration.polishModel,
      // #4473: the EG-1 size the run FROZE, never the size preferred when it ends.
      provider == .egOne ? configuration.localPolishModel?.size?.rawValue : nil)
  }

  /// `.skipped` when nothing was ever asked (no provider, or every part was a deliberate
  /// bypass); `.failed` when the polisher was asked and produced nothing; `.partial`/`.success`
  /// otherwise. Never conflates a bypass with a failure — see `Part.polishWasAttempted`.
  private func summarizedPolishOutcome() -> TelemetryService.FileImportPolishOutcome {
    let attempted = parts.filter(\.polishWasAttempted).count
    let polished = parts.filter { $0.polishWasAttempted && $0.wasPolished }.count
    return TelemetryService.fileImportPolishOutcome(
      attemptedParts: attempted, polishedParts: polished)
  }

  // MARK: - The run

  private func run(generationAtStart: Int, copy: CopyRun? = nil) async {
    // Captured BEFORE the first await (#2809 addendum §3 B4): the success-path release
    // below (`releaseDecodedAudio()`) clears the coordinator's OWN `decodedSamples`, so the
    // speaker step — which runs after that release — must work from its own array, not the
    // coordinator's variable, or it would receive an empty buffer.
    let analysisSamples = decodedSamples
    // #3546: this run's own receipt, captured before any await; the engine records into
    // it synchronously at its vendor boundary.
    let receipt = runInferenceReceipt
    do {
      transcribingFraction = nil
      // #5414: the FILE's language, frozen at Start (nil for Automatic), never dictation's.
      let language = runPlan?.choice.languageCode
      let onProgress: @MainActor @Sendable (Double) -> Void = { [weak self] fraction in
        self?.noteTranscribing(fraction: fraction, generationAtStart: generationAtStart)
      }
      let result: ASRResult
      if let copy {
        result = try await transcribeOnCopy(
          copy, language: language, onProgress: onProgress, receipt: receipt,
          generationAtStart: generationAtStart)
      } else {
        result = try await transcribe(
          decodedSamples, language, onProgress, { receipt.record(true) })
      }
      // The engine's last word may land below 1 (a trailing window under the padded tail):
      // the transcript is in hand, so the row is done.
      if generationAtStart == generation { transcribingFraction = 1 }
      // **The generation guard comes FIRST, before any shared write.** A slow
      // transcription that returns after the user stopped and chose another file
      // belongs to a run nobody is watching; clearing `decodedSamples` on the way
      // out erased the NEW file's audio while its Ready screen stayed up, and the
      // next Start then transcribed an empty buffer. Found by Codex.
      guard generationAtStart == generation else { return }
      // AFTER the guard. It sat one line above it, which predates this chunk and did not
      // matter while nothing persisted it. History does now, so a superseded run could
      // stamp its language onto a row belonging to the file the user replaced. Found by
      // Codex.
      // The language the person set for this file, when the engine names none (Parakeet).
      engineReportedLanguage = result.language ?? language
      // No words: the audio stays for another try, maybe with another model (#5613).
      guard !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        // #5414: a model that stopped early with no text did not hear silence: the ordinary
        // failure, never "no speech found".
        if result.incomplete != nil {
          reportRunTelemetry(outcome: .asrFailed, asrOutcome: .failed)
          showRejection(.failed("incomplete"))
          return
        }
        reportRunTelemetry(outcome: .noSpeech, asrOutcome: .noSpeech)
        showRejection(.noSpeechFound)
        return
      }
      releaseDecodedAudio()
      // #5414: an incomplete transcription keeps its words, with no mark on screen; the flag
      // goes to the History row.
      runIncomplete = result.incomplete
      rawTranscript = result.text
      let attemptID = UUID()
      currentImportAttemptID = attemptID
      let durationMs = file.map { Int(($0.seconds * 1000.0).rounded()) }
      retainedTimingSidecar = TranscriptTimingSidecar.build(
        from: result, attemptID: attemptID, mediaEndMs: durationMs)
      // ADDED earlier gate (#2809 addendum §3 B4): the speaker step only ever runs on words
      // already durable. `polishAll`'s own gate at its entry stays — it also protects the
      // re-polish path, which never reaches here.
      let rawOutcome = await checkRawPrerequisite(generationAtStart: generationAtStart)
      guard generationAtStart == generation, Task.isCancelled == false else { return }
      switch rawOutcome {
      case .holds: break
      case .failed:
        await finishRun(savingDocument: false, asrOutcome: .success)
        return
      case .superseded: return
      }
      // Launched, never awaited here: the speaker step must not add its own deadline
      // (20s minimum, scaling with file length) to every import's polish latency for a
      // dormant limb nothing shows yet — awaiting it before `polishAll` did exactly that
      // (found by cloud review). It runs fully detached from this function and from the
      // engine claim `start()` holds: the step touches no ASR engine, so there is nothing
      // for holding the claim through it to protect. `stop()` cancels it directly; a
      // superseded run's own generation guards inside `runSpeakerStep` discard its result
      // either way.
      speakerStepTask?.cancel()
      // Captured HERE, not re-read later: identifies which DOCUMENT this background pass is
      // for, independent of `generation` — `rePolish()` ("Clean it again") bumps `generation`
      // for the SAME document without restarting speaker analysis, and the OLD generation
      // check alone used to make this pass discard the only analysis this document will ever
      // get (found by cloud review). `choose`/`startOver` still invalidate this correctly:
      // both reset `originalHistoryRow` before any later save gives it a new id.
      let historyIDAtStart = historyID
      // #2811, phase 4: retained for a possible "Try again," a genuinely NEW retention this
      // phase adds — `analysisSamples` itself is a local (freed once this function returns),
      // and `wordTimings`/`wordTimingCoverage` were never stored at all before. Cleared at the
      // points `decodedSamples` itself resets, and once the pass settles on an outcome no
      // retry could change (see the declaration).
      retainedAnalysisSamples = analysisSamples
      retainedWordTimings = result.wordTimings
      retainedWordTimingCoverage = result.wordTimingCoverage
      retainedSegmentTimings = result.segmentTimings
      speakerStepState = .inProgress
      // #2851 follow-up: AWAITED, not detached. The cleanup runs per speaker section, so it
      // needs the turns first. The step is bounded (`SpeakerLabeler`), touches no ASR engine,
      // and `stop()` cancels it; a cancelled or stale step returns nil and the document is
      // cleaned as single-speaker passages.
      phase = "Finding who said what"
      let stepTask = Task { [weak self] () async -> Void in
        await self?.runSpeakerStep(
          analysisSamples: analysisSamples, historyIDAtStart: historyIDAtStart,
          timings: SpeakerTimings(
            words: result.wordTimings, wordCoverage: result.wordTimingCoverage,
            segments: result.segmentTimings, rawText: result.text))
      }
      speakerStepTask = stepTask
      await stepTask.value
      guard generationAtStart == generation else { return }
      // #5414: a copy run readies its polisher only now, after the copy has unloaded, so the
      // speech model and the polisher are not in memory together.
      if copy != nil, let configuration = runConfiguration {
        phase = "Preparing cleanup"
        localPolisherIsReady = await prepareLocalPolish(configuration)
        guard generationAtStart == generation else { return }
      }
      phase = "Dividing it up to clean"
      let cut = FileImportDocumentMath.cleanupPieces(
        turns: pendingSpeakerResult?.turns, rawText: result.text,
        maximumWords: FileImportDocumentMath.partCeiling(runConfiguration))
      await polishAll(
        cut.pieces, turnIDs: cut.turnIDs, gaps: cut.gaps, generationAtStart: generationAtStart,
        asrOutcome: .success)
    } catch is CancellationError {
      guard generationAtStart == generation else { return }
      releaseDecodedAudio()
      // Stop already set the visible state; there is nothing to say.
    } catch {
      guard generationAtStart == generation else { return }
      // The audio stays: Try again must not read the file a second time (#5613).
      // #5414: the copy's model was removed or replaced since Start: today's "not installed".
      if error is ImportedModelUnavailable {
        showRejection(.engineNotInstalled)
        return
      }
      if let configuration = runConfiguration {
        captureASRFailure(error, configuration.backendType)
      }
      reportRunTelemetry(outcome: .asrFailed, asrOutcome: .failed)
      showRejection(FileImportDocumentMath.rejection(for: error))
    }
  }

  /// #5414: load the copy, decode the whole file on it, unload it. The copy is unloaded exactly
  /// once on every end (success, error, Stop) before this returns, so the claim the caller
  /// releases afterwards never outlives a loaded copy. The ImportedFileTranscriber order.
  private func transcribeOnCopy(
    _ copy: CopyRun, language: String?,
    onProgress: @escaping @MainActor @Sendable (Double) -> Void,
    receipt: InferenceReceipt<Bool>, generationAtStart: Int
  ) async throws -> ASRResult {
    let result: ASRResult
    do {
      try await copy.engines.load(copy.selection)
      try Task.checkCancellation()
      if generationAtStart == generation { phase = "Writing down what was said" }
      result = try await copy.engines.transcribe(
        decodedSamples, language: language, onProgress: onProgress,
        onInferenceEntered: { receipt.record(true) })
    } catch {
      await copy.engines.unload()
      throw error
    }
    await copy.engines.unload()
    return result
  }

  /// The phase-2 speaker step, now feeding phase-3 turn assembly and storage (#2810
  /// addendum §3 C-E). Runs the bounded, cancellable analysis on the captured PCM, guards
  /// on DOCUMENT IDENTITY once more before recording anything. `speakerAnalysis` (in-memory,
  /// analyzer-only) is read only by telemetry and the log; `speakerStepState` (#2811, phase 4)
  /// is the UI-facing signal, set to `.finished` here on EVERY exit path via `defer` — success,
  /// an early return, or cancellation — but only for the document this pass was FOR, so a
  /// stale completion can never mark a NEWER document's own in-progress pass as finished.
  private func runSpeakerStep(
    analysisSamples: [Float], historyIDAtStart: UUID?, timings: SpeakerTimings
  ) async {
    let wordTimingCoverage = timings.wordCoverage
    defer {
      if historyIDAtStart == historyID {
        speakerStepState = .finished
        releaseRetryInputsIfNoLongerRetryable()
      }
    }
    let durationSeconds = file?.seconds ?? 0
    let analysisStart = CFAbsoluteTimeGetCurrent()
    let outcome = await speakerLabeler(analysisSamples, durationSeconds)
    let analysisMs = Int(((CFAbsoluteTimeGetCurrent() - analysisStart) * 1000).rounded())
    // Gates on the DOCUMENT this pass is for, not on `generation`: `rePolish()` ("Clean it
    // again") bumps `generation` for the SAME document without restarting speaker analysis,
    // and gating on generation alone made a re-polish right after import discard the only
    // analysis this document will ever get (found by cloud review). `choose`/`startOver`
    // still invalidate this correctly — both reset `originalHistoryRow` before any later
    // save gives it a new id. A genuine Stop is caught by `!Task.isCancelled`, since `stop()`
    // does not always bump `generation` either (a direct Stop press after the visible run
    // already finished leaves it untouched).
    guard historyIDAtStart == historyID, !Task.isCancelled else { return }
    speakerAnalysis = outcome
    await AppLogger.shared.log(
      "[SpeakerLabeler] outcome=\(FileImportDocumentMath.speakerLogOutcome(outcome)) speakers=\(FileImportDocumentMath.speakerLogCount(outcome)) ms=\(analysisMs) timed=\(wordTimingCoverage?.timed ?? -1) total=\(wordTimingCoverage?.total ?? -1)",
      level: .info, category: "FileImportCoordinator")
    // The log line above is itself a suspension point; re-check rather than assume the
    // first guard still holds by the time telemetry fires. Found by Codex.
    guard historyIDAtStart == historyID, !Task.isCancelled else { return }
    emitSpeakerTelemetry(outcome, durationSeconds, analysisMs, wordTimingCoverage)

    await runTurnStorage(outcome: outcome, timings: timings, historyIDAtStart: historyIDAtStart)
  }

  /// The timing inputs one speaker pass assembles turns from, snapshotted together so an
  /// initial pass and a retry read the same document's values (#3735 §3.10). `rawText` is the
  /// text the ranges index (`ASRResult.text`, kept as `rawTranscript`).
  struct SpeakerTimings: Sendable {
    let words: [ASRWordTiming]?
    let wordCoverage: ASRWordTimingCoverage?
    let segments: [ASRSegmentTiming]?
    let rawText: String
  }

  /// Phase 3: turn assembly, background turn-safe cleanup, and storage (#2810 addendum §3
  /// C-E, §2.5 item 4). Never awaited by `run()` — reached only from `runSpeakerStep`, itself
  /// already fully detached. Sequenced strictly after the visible document's own cleanup
  /// finishes, and claims the same engine admission the visible run does for its own
  /// duration, exactly as round 2 of the addendum's review settled.
  private func runTurnStorage(
    outcome: SpeakerAnalysis, timings: SpeakerTimings, historyIDAtStart: UUID?
  ) async {
    guard historyID != nil else { return }
    let passStart = CFAbsoluteTimeGetCurrent()

    // Every STALENESS check gates on document identity (see `runSpeakerStep`'s comment):
    // `rePolish()` bumps `generation` for the SAME document without restarting this pass,
    // and gating on generation alone discarded the only analysis a document would ever get
    // (found by cloud review). A genuine Stop is caught by `!Task.isCancelled`, which
    // `stop()`'s unconditional cancel sets regardless of whether it also bumped `generation`.
    guard historyIDAtStart == historyID, !Task.isCancelled else { return }

    guard
      let (assembledTurns, assembledAnalysis) = await assembleTurnsOrPersistTerminal(
        outcome: outcome, timings: timings, historyIDAtStart: historyIDAtStart)
    else { return }
    guard historyIDAtStart == historyID, !Task.isCancelled else { return }

    // #2851 follow-up: nothing is written here. The turns wait for their section cleanup and
    // are written once, cleaned, by `finishRun` (or raw, by a refused cleanup).
    pendingSpeakerResult = SpeakerStepResult(
      analysis: assembledAnalysis, turns: assembledTurns, terminalOutcome: nil)
    await AppLogger.shared.log(
      "[TurnStorage] assembled turns=\(assembledTurns.count) both=\(assembledTurns.filter { $0.speakerId == TurnAssembler.bothSpeakersID }.count) ms=\(Self.elapsedMs(since: passStart))",
      level: .info, category: "FileImportCoordinator")
  }

  /// The analysis/assembly PREFIX shared by the ordinary post-import pass
  /// (`runTurnStorage`) and a "Try again" retry (#2811 §3 Design: "the two entry points share
  /// the analysis/assembly PREFIX and the persistence step; only the cleanup SUFFIX
  /// differs"). Extracted rather than duplicated, since a future fix to any of these three
  /// branches (non-labeled, missing timings, all-unknown) would otherwise need applying twice.
  ///
  /// `nil` means a terminal outcome was already persisted by THIS call (non-labeled, missing
  /// timings, or all-unknown), or the pass went stale/cancelled mid-assembly — either way the
  /// caller must stop, writing nothing further. Non-nil hands back turns ready for EITHER
  /// cleanup (the ordinary path) or direct persistence (retry, which skips cleanup).
  private func assembleTurnsOrPersistTerminal(
    outcome: SpeakerAnalysis, timings: SpeakerTimings, historyIDAtStart: UUID?
  ) async -> (turns: [Turn], analysis: TranscriptSpeakerAnalysis)? {
    if case .single = outcome, let words = timings.words {
      // Numbers only: the longest gaps the paragraph rule saw (#4611 T4 tuning).
      let summary = SingleSpeakerParagraphs.gapSummary(words: words, rawText: timings.rawText)
      await AppLogger.shared.log(
        "[TurnStorage] single gaps=\(summary) units=\(words.count)", level: .info,
        category: "FileImportCoordinator")
    }
    // The one assembly (shared with Transcribe again with, #4611): paragraphs for one voice,
    // speaker turns for several, or the analysis alone. Off the main actor and cancellable.
    let result = await FileImportTurnAssembly.assemble(
      outcome: outcome, words: timings.words, segments: timings.segments,
      rawText: timings.rawText)
    // A stale/cancelled pass writes NOTHING, matching every other staleness guard in this
    // file. Compares against the LIVE `historyID`, never a value captured at entry.
    guard historyIDAtStart == historyID, !Task.isCancelled else { return nil }
    switch result {
    case .turns(let turns, let analysis):
      return (turns, analysis)
    case .none(let analysis, let turnsOutcome, let labeledWithoutTurns):
      pendingSpeakerResult = SpeakerStepResult(
        analysis: analysis, turns: nil, terminalOutcome: turnsOutcome)
      if labeledWithoutTurns {
        // #2919: the one line that says WHY a labeled analysis stored no turns. Logged AFTER
        // the assignment, so a replaced document's failure never lands on the next one.
        let coverage = retainedWordTimingCoverage
        let speakers: String =
          if case .labeled(let count, _) = outcome { "\(count)" } else { "n/a" }
        await AppLogger.shared.log(
          "[TurnStorage] no speaker turns: timed=\(coverage?.timed ?? -1) total=\(coverage?.total ?? -1) speakers=\(speakers)",
          level: .info, category: "FileImportCoordinator")
      }
      return nil
    }
  }

  /// Whether word-path turns name at least one real speaker (not unknown, not Both).
  static func bindsIndividualSpeaker(_ turns: [Turn]) -> Bool {
    turns.contains {
      $0.speakerId != TurnAssembler.unknownSpeakerID && $0.speakerId != TurnAssembler.bothSpeakersID
    }
  }

  /// Why the Done screen should show a speaker-analysis notice right now, if at all (#2811 §4
  /// invariant, refined by chunk review): `.failed` (a real analyzer failure) and
  /// `.unresolved` (admission-refused/polisher-unavailable, which write NOTHING at all,
  /// leaving the row exactly as it was) are DISTINCT stored outcomes and must read as
  /// distinct notices — collapsing them into one generic message is exactly the "success
  /// transitions straight to a silently-unresolved state" gap the §3 Design "failure
  /// authority" correction exists to close. Reads the STORED field via `currentHistoryRow`,
  /// never the in-memory analyzer-only `speakerAnalysis`. `.none` while a pass is
  /// `.inProgress`, and for `.single`/`.labeled`, which have nothing to retry.
  enum SpeakerNoticeReason: Equatable, Sendable { case none, failed, unresolved }

  var speakerNoticeReason: SpeakerNoticeReason {
    // No retained-audio guard here (cloud review of PR #2846): a notice can be owed for an
    // outcome no retry could change, whose audio has already been released. `choose`/
    // `startOver` reset both the step and the document identity, so no notice survives them.
    guard speakerStepState == .finished, let historyID,
      let current = currentHistoryRow(historyID)
    else { return .none }
    switch current.speakerAnalysis {
    case .failed: return .failed
    // `.unanalyzed`/`nil` both mean "no outcome ever landed" — `nil` is a pre-#2810 legacy
    // row's decode default (Transcript.swift's own documented reading), `.unanalyzed` is the
    // enum's own explicit spelling of the same fact; neither is ever chosen over the other by
    // this codebase's own writers, so both read as the same `.unresolved` notice.
    case .unanalyzed, nil: return .unresolved
    case .single, .labeled: return .none
    }
  }

  /// Whether "Try again" should be offered right now: a notice is showing, the audio to run
  /// against is still held, and the stored outcome is one a retry could change. Both notice
  /// reasons are eligible in principle (§4's invariant); the one exception is a
  /// `.noWordTimings` failure whose timing data can never bind a speaker, where a retry
  /// would only reach the same failure again (cloud review of PR #2846).
  var canRetrySpeakerAnalysis: Bool {
    // Never while a cleanup runs (second-pass review): a retry that landed mid-cleanup would
    // replace the turns that cleanup never sectioned. `rePolish` refuses the mirror case.
    guard !isRunning, speakerNoticeReason != .none, !retainedAnalysisSamples.isEmpty, let historyID,
      let current = currentHistoryRow(historyID)
    else { return false }
    return retryCouldChange(current.speakerAnalysis)
  }

  /// Re-runs speaker analysis and turn assembly from retained state, then PERSISTS that
  /// result and places the cleanup already on disk onto it (#2811 §3 Design "retry must not
  /// silently re-run cleanup, but it MUST still persist its result"; #2851: no cleanup of
  /// its own, the alignment reads the document's). Shares the analysis/assembly PREFIX with
  /// the ordinary pass via `assembleTurnsOrPersistTerminal` and the same persistence step.
  ///
  /// Synchronous and task-owning, matching `rePolish()`'s own shape (found by chunk review:
  /// an `async` entry point that never assigned `speakerStepTask` ran in the CALLER's task,
  /// so `stop()`/`choose()`/`startOver()`'s existing `speakerStepTask?.cancel()` targeted the
  /// PREVIOUS pass and never touched a running retry at all).
  func retrySpeakerAnalysis() {
    guard canRetrySpeakerAnalysis, let historyIDAtStart = historyID else { return }
    let analysisSamples = retainedAnalysisSamples
    let timings = SpeakerTimings(
      words: retainedWordTimings, wordCoverage: retainedWordTimingCoverage,
      segments: retainedSegmentTimings, rawText: rawTranscript)
    speakerStepState = .inProgress
    speakerStepTask = Task { [weak self] in
      // #4075 S1: a Stop's writes for this row land before the retry writes it.
      await self?.awaitSettlement()
      guard let self, Task.isCancelled == false, historyIDAtStart == self.historyID else {
        if let self, historyIDAtStart == self.historyID { self.speakerStepState = .finished }
        return
      }
      await self.runRetryAnalysis(
        analysisSamples: analysisSamples, timings: timings, historyIDAtStart: historyIDAtStart)
      // Read AFTER the retry's own write, from the STORED outcome (§3 Design "failure
      // authority" correction) — never the in-memory analyzer-only `speakerAnalysis`, and
      // never assumed from whether `runRetryAnalysis` itself returned normally, since a
      // stale/cancelled retry also returns normally having written nothing. Both staleness
      // signals are required (found by chunk review): Stop cancels this task but leaves
      // `historyID` in place, so the identity check alone would read the untouched failed
      // row as "still failed" and blame the analyzer for a retry the user abandoned.
      // The retry's write lands at the end of the re-clean it starts; report from the ROW
      // after that, so a write that failed is not reported as a recovery (second-pass review).
      guard !Task.isCancelled, historyIDAtStart == self.historyID else { return }
      if let running = self.runTask { await running.value }
      guard !Task.isCancelled, historyIDAtStart == self.historyID,
        let current = self.currentHistoryRow(historyIDAtStart)
      else { return }
      switch current.speakerAnalysis {
      // The same two outcomes that clear `speakerNoticeReason`: a one-voice result is a
      // successful analysis too, not a failure the user needs to retry.
      case .single, .labeled: self.emitSpeakerRetryTelemetry(.recovered)
      case .failed, .unanalyzed, nil: self.emitSpeakerRetryTelemetry(.stillFailed)
      }
    }
  }

  private func runRetryAnalysis(
    analysisSamples: [Float], timings: SpeakerTimings, historyIDAtStart: UUID
  ) async {
    let wordTimingCoverage = timings.wordCoverage
    // Every comparison below reads the LIVE `historyID` property — never a locally-bound
    // value of the same name, which would shadow it and neuter the staleness check (the
    // exact defect found by chunk review in an earlier version of this function).
    defer {
      if historyIDAtStart == historyID {
        speakerStepState = .finished
        releaseRetryInputsIfNoLongerRetryable()
      }
    }
    let durationSeconds = file?.seconds ?? 0
    let analysisStart = CFAbsoluteTimeGetCurrent()
    let outcome = await speakerLabeler(analysisSamples, durationSeconds)
    let analysisMs = Int(((CFAbsoluteTimeGetCurrent() - analysisStart) * 1000).rounded())
    guard historyIDAtStart == historyID, !Task.isCancelled else { return }
    speakerAnalysis = outcome
    await AppLogger.shared.log(
      "[SpeakerLabeler] outcome=\(FileImportDocumentMath.speakerLogOutcome(outcome)) speakers=\(FileImportDocumentMath.speakerLogCount(outcome)) ms=\(analysisMs) timed=\(wordTimingCoverage?.timed ?? -1) total=\(wordTimingCoverage?.total ?? -1) retry=true",
      level: .info, category: "FileImportCoordinator")
    guard historyIDAtStart == historyID, !Task.isCancelled else { return }
    emitSpeakerTelemetry(outcome, durationSeconds, analysisMs, wordTimingCoverage)
    guard historyID != nil, historyID == historyIDAtStart else { return }

    guard
      let (assembledTurns, assembledAnalysis) = await assembleTurnsOrPersistTerminal(
        outcome: outcome, timings: timings, historyIDAtStart: historyIDAtStart)
    else {
      // A terminal result (one voice, no timings, all unknown): written now, since no
      // cleanup follows to write it.
      guard historyIDAtStart == historyID, !Task.isCancelled else { return }
      await writeSpeakerFields(cleanupOutcome: .stored)
      return
    }
    guard historyIDAtStart == historyID, !Task.isCancelled else { return }
    // #2851 follow-up: the new turns need their own section cleanup before they are shown;
    // `rePolish` cuts the sections from `pendingSpeakerResult` and `finishRun` writes them.
    pendingSpeakerResult = SpeakerStepResult(
      analysis: assembledAnalysis, turns: assembledTurns, terminalOutcome: nil)
    // The step is done as far as `rePolish`'s guard is concerned; the `defer` above sets the
    // same value again on the way out.
    speakerStepState = .finished
    rePolish()
  }

  /// Renames a speaker id across every turn showing it (#2811, phase 4 of #2807). Re-fetches
  /// the row's CURRENT analysis and turns TOGETHER, atomically, immediately before writing —
  /// never a value captured when a popover opened, which the plan's own grounded review
  /// found unsafe against a rename or a background turn-storage pass racing this one (§3
  /// Design correction 2). Callable from either screen; both are ordinary, symmetric callers
  /// of the same underlying write.
  func renameSpeaker(id: String, name: String) async -> RenameFailure? {
    let sent = NameOnTheWay(name: name, historyID: historyID)
    namesOnTheWay[id] = sent
    defer { if namesOnTheWay[id]?.request == sent.request { namesOnTheWay[id] = nil } }
    return await writeSpeakerName(id: id, name: name)
  }

  private func writeSpeakerName(id: String, name: String) async -> RenameFailure? {
    // #4075 S1: the rename belongs to the row it was pressed on, captured before any wait. A
    // Stop's writes for that row land first, so the rename reads what they left; if another
    // file replaced it meanwhile, or the caller was cancelled, nothing is sent.
    let pressedOn = historyID
    await awaitSettlement()
    guard pressedOn == historyID, Task.isCancelled == false else {
      emitRenameTelemetry(.failed)
      return RenameFailure(message: RenameFailure.couldNotSaveName, currentName: nil)
    }
    guard let historyIDForWrite = pressedOn,
      let current = verifiedHistoryRow(for: historyIDForWrite),
      current.turns != nil, let analysis = current.speakerAnalysis
    else {
      emitRenameTelemetry(.failed)
      return RenameFailure(message: RenameFailure.couldNotSaveName, currentName: nil)
    }
    // #4075 S1: a cancelled caller sends no new write.
    guard Task.isCancelled == false else {
      emitRenameTelemetry(.failed)
      return RenameFailure(
        message: RenameFailure.couldNotSaveName, currentName: current.speakerNames?[id])
    }
    // The rename belongs to the row it was pressed on (`historyIDForWrite`), not to a cleanup
    // generation: once sent, its real outcome is reported once, even if the caller is
    // cancelled or another file replaced this one while it waited.
    let outcome: Result<Bool, any Error>
    do {
      outcome = .success(
        try await writeExplicitRename(historyIDForWrite, analysis, current.turns, (id, name)))
    } catch {
      outcome = .failure(error)
    }
    switch outcome {
    case .success(true):
      // Neither `turns` nor `speakerNames` below is itself an `@Observable`-tracked stored
      // property — they read through `currentHistoryRow`, a closure Observation cannot see
      // into — so nothing would tell a view to re-render after a successful rename without
      // this. Bumping it is what makes "every turn showing that speaker id re-renders" true.
      // Only while this row is still the document on screen: a replacement is not re-rendered
      // for a rename of a row it does not show.
      if historyID == historyIDForWrite { speakerFieldsRevision += 1 }
      emitRenameTelemetry(.saved)
      return nil
    case .success(false):
      emitRenameTelemetry(.failed)
      return RenameFailure(message: RenameFailure.recordingRemoved, currentName: nil)
    case .failure:
      emitRenameTelemetry(.failed)
      // The name as it is NOW, read after the wait, not the copy taken before it.
      return RenameFailure(
        message: RenameFailure.couldNotSaveName,
        currentName: currentHistoryRow(historyIDForWrite)?.speakerNames?[id])
    }
  }

  /// The rename popover closed on Escape or a blank name (plan §3d). Telemetry only; nothing
  /// to write and nothing to revert, since neither path ever reached `renameSpeaker`.
  func noteRenameCancelled() {
    emitRenameTelemetry(.cancelled)
  }

  /// The Done step's turn view just appeared for the current document (#2811 §3e). Reported
  /// once per document per launch; a re-appearance for the same row is not a new fact.
  func noteTurnsDisplayed() {
    guard let historyID, displayedTurnHistoryIDs.insert(historyID).inserted else { return }
    emitTurnsDisplayedTelemetry()
  }

  private static func elapsedMs(since start: CFAbsoluteTime) -> Int {
    Int(((CFAbsoluteTimeGetCurrent() - start) * 1000).rounded())
  }

  /// The one place `runTurnStorage` writes and reports telemetry, so every branch — success,
  /// a deleted row, or a save failure — is classified consistently (#2810 addendum §3a: the
  /// metric must never claim persistence that did not happen).
  /// `outcome: nil` means "write silently ON SUCCESS" — used only for `.failed`/`.timedOut`/
  /// `.cancelled` analyzer outcomes, which `emitSpeakerTelemetry` already reported; a
  /// successful write here has nothing new to say. A FAILED write is always new information
  /// (the analyzer's own event says nothing about whether persisting that failure reason
  /// succeeded), so `saveFailed`/`rowDeleted` are reported even when `outcome` is nil —
  /// found by chunk review round 2.
  private func mergeAndReport(
    historyID: UUID, analysis: TranscriptSpeakerAnalysis, turns: [Turn]?,
    outcome: TelemetryService.FileImportTurnsOutcome?, turnCount: Int?, fallbackTurnCount: Int,
    passStart: CFAbsoluteTime, stillOwned: @escaping @MainActor () -> Bool
  ) async -> Bool {
    // #4075 S1: an ordinary source that was stopped, replaced or cancelled sends nothing new.
    guard stillOwned() else { return true }
    let saveFailed: Bool
    let rowDeleted: Bool
    do {
      let saved = try await mergeSpeakerFields(
        historyID, importAttempt(of: historyID), analysis, turns)
      saveFailed = false
      rowDeleted = !saved
      // Keeps this coordinator's OWN in-memory snapshot in step with what was just
      // persisted. `withImportResult` (used by a later "Clean it again" / `rePolish`'s
      // `savePolishedToHistory`) never touches the speaker fields, so it PRESERVES
      // whatever `originalHistoryRow` already carries — but only if this write updates
      // that carried value first. Without this, a re-polish after turn storage silently
      // overwrote the just-saved speaker analysis, names and turns back to nil, because
      // `originalHistoryRow` never learned about this write (found by whole-diff review).
      // Guarded by id: `originalHistoryRow` can be nil, or belong to a DIFFERENT file
      // chosen while this background pass was still running.
      //
      // KNOWN LIMIT for phase 4 (second-pass review): this closes the loop for writes THIS
      // coordinator makes, but `originalHistoryRow` is still a private snapshot — an
      // explicit rename (`mergeSpeakerFields`'s `explicitRename:` parameter) applied from
      // anywhere else against the SAME row would not update it, and a later re-polish here
      // would silently revert that rename via `withImportResult`. Not reachable today: no
      // UI calls `explicitRename` yet (phase 4 ships that). Phase 4's rename design should
      // either read the row fresh from History at write time or push its own update through
      // this same path rather than assuming this cache is authoritative.
      if saved, originalHistoryRow?.id == historyID {
        originalHistoryRow = originalHistoryRow?.mergingSpeakerFields(
          analysis: analysis, turns: turns)
      }
    } catch {
      saveFailed = true
      rowDeleted = false
    }
    let reportedOutcome: TelemetryService.FileImportTurnsOutcome? =
      saveFailed ? .saveFailed : (rowDeleted ? .rowDeleted : outcome)
    guard let reportedOutcome else { return !saveFailed }
    // #4075 S1: claimed BEFORE the log's await, by the row's own id, so a Stop's settlement and
    // the run's own write finishing together report the row once, even after another file
    // replaced it.
    let emitted = turnsTelemetryReported.insert(historyID).inserted
    await AppLogger.shared.log(
      "[TurnStorage] outcome=\(reportedOutcome.rawValue) turns=\(turnCount ?? 0) fallback=\(fallbackTurnCount) emitted=\(emitted) ms=\(Self.elapsedMs(since: passStart))",
      level: .info, category: "FileImportCoordinator")
    guard emitted else { return !saveFailed }
    // #4075 S1: the dedupe mark belongs to the document on screen; a settlement finishing
    // for a replaced document reports its outcome without claiming the new one's mark.
    emitTurnTelemetry(
      reportedOutcome, reportedOutcome == .stored ? turnCount : nil, fallbackTurnCount)
    return !saveFailed
  }

  /// Ends the physical hold and wakes whatever deferred itself because of it.
  ///
  /// **A deferral needs a wake-up or it is just a stall.** `EngineCoordinator`
  /// defers a speech-engine switch while an import runs, `PipelineSettingsSync`
  /// defers tearing down a polish runtime this run pinned, and crash recovery
  /// defers a replay. All three were written to be retried when the blocker
  /// clears, and nothing was telling them it had. A settings change made during
  /// a long import then sat pending until some unrelated event happened to poke
  /// the same paths. Found by Codex.
  private func finishEngineHold() {
    isEngineHeld = false
    heldLocalPolishModel = nil
    heldOllamaModel = nil
    onEngineReleased()
  }

  /// Drops the decoded audio once the engine is done with it.
  ///
  /// At 16 kHz mono float this is ~230 MB per hour of recording, and a re-polish
  /// needs only `rawTranscript`, so holding it for the life of the app would cost
  /// the user hundreds of megabytes for a document they have already read. Found
  /// by cloud review. Only ever called after the generation guard, so it can
  /// never drop audio belonging to a NEWER selection. A run that ends with no words keeps
  /// it (#5613); choosing another file or Start over then drops it.
  private func releaseDecodedAudio() { decodedSamples = [] }

  /// Runs every part, one at a time, publishing each as it lands.
  ///
  /// One at a time is not a simplification: the polish server has a single
  /// inference slot, so parts in parallel would queue inside it and the progress
  /// the user sees would stop meaning anything.
  private func polishAll(
    _ pieces: [String], turnIDs: [String?] = [], gaps: [String] = [], generationAtStart: Int,
    asrOutcome: TelemetryService.FileImportASROutcome?
  ) async {
    // The pieces `placedPassages()` locates for the Marked up view, set at the one place the
    // split exists so the placement and the cleanup work on the same cut.
    pendingPieces = pieces
    // #2772 finding 11: DURABLE BEFORE THE SLOW HALF, at the one entry both callers pass
    // through. Guarding inside `run` covered only the first transcription; a re-polish
    // reaches the cleanup directly, so a document whose original write was refused could
    // lose everything to a second interrupted cleanup. Found by Codex.
    // A re-polish after the user DELETED the row writes it again under the same id, which is
    // deliberate and not the case the update-only rule exists for. Pressing Clean it again is
    // asking for the work on this document; the rule protects a deletion made while work was
    // already running, where the user is not looking at the page and gets no say.
    // #4075 S1: one decision per run, shared with `run`'s gate. A deletion between the two
    // gates does not make this one insert again: that is the deletion the update-only rule
    // protects. A new Clean it again run gets a fresh prerequisite, so it still may.
    let rawOutcome = await checkRawPrerequisite(generationAtStart: generationAtStart)
    guard generationAtStart == generation, Task.isCancelled == false else { return }
    switch rawOutcome {
    case .holds: break
    case .failed:
      await finishRun(savingDocument: false, asrOutcome: asrOutcome)
      return
    case .superseded: return
    }
    guard !pieces.isEmpty else {
      await finishRun(savingDocument: true, asrOutcome: asrOutcome)
      return
    }
    // AFTER the durability gate: the words are transcribed and in History before the
    // cleanup is refused, so the refusal costs the cleanup and nothing else.
    guard localPolisherIsReady else {
      reportRunTelemetry(outcome: .success, asrOutcome: asrOutcome, polishOutcome: .notReady)
      showRejection(.polisherNotReady, settlesHistoryFirst: true)
      await settleRefusedCleanup(generationAtStart: generationAtStart)
      if generationAtStart == generation { announceRunEnd(.needsAttention) }
      return
    }
    guard Task.isCancelled == false, generationAtStart == generation else { return }
    phase = "Cleaning it up"
    state = .polishing(done: 0, total: pieces.count)
    var nextIndex = 0
    var rejectedDelivery = false
    var acceptingOutcomes = true
    defer { acceptingOutcomes = false }

    func append(_ index: Int, _ outcome: FileImportRunner.PartOutcome) -> Bool {
      // Re-read AFTER the await: a Stop during this part must not write into
      // a run the user has already ended.
      guard Task.isCancelled == false, generationAtStart == generation else { return false }
      guard index == nextIndex, pieces.indices.contains(index) else {
        rejectedDelivery = true
        return false
      }
      parts.append(
        Part(
          id: index, text: outcome.displayText, isUnpolished: outcome.isUnpolished,
          wasPolished: outcome.polishedText != nil,
          polishWasAttempted: outcome.wasPolishAttempted,
          turnID: index < turnIDs.count ? turnIDs[index] : nil,
          trailingGap: index < gaps.count ? gaps[index] : "",
          cloudSetup: outcome.cloudSetup))
      nextIndex += 1
      state = .polishing(done: nextIndex, total: pieces.count)
      return true
    }
    do {
      try await processParts(pieces, engineReportedLanguage) { index, outcome in
        guard acceptingOutcomes, rejectedDelivery == false else { return false }
        return append(index, outcome)
      }
    } catch is CancellationError {
      guard Task.isCancelled == false, generationAtStart == generation, rejectedDelivery else {
        return
      }
    } catch {
      // The processor could not finish its roster. Preserve accepted results and
      // disclose the remaining source as unpolished, without a processing retry.
    }
    acceptingOutcomes = false
    guard Task.isCancelled == false, generationAtStart == generation else { return }
    for index in nextIndex..<pieces.count {
      // A missing or invalid delivery follows the same failure path as a throw.
      // A part that could not run at all still appears, carrying its raw
      // words. A gap in the document would be the silent failure. This part WAS an
      // attempt (the call threw rather than declining), so it counts toward `.failed`,
      // never `.skipped`.
      guard append(index, FileImportRunner.PartOutcome(text: pieces[index], polishedText: nil))
      else { return }
    }
    guard Task.isCancelled == false, generationAtStart == generation else { return }
    await finishRun(savingDocument: true, asrOutcome: asrOutcome)
  }

  /// The History writes a cleanup refused before it started still owes.
  private func settleRefusedCleanup(generationAtStart: Int) async {
    // #4075 S1: the refusal shows at once; its History writes still owe this run a result.
    persistenceSettlingGeneration = generationAtStart
    defer {
      if persistenceSettlingGeneration == generationAtStart {
        persistenceSettlingGeneration = nil
      }
    }
    // #3903: a Clean it again refused here keeps the completed cleanup it would have
    // replaced, on screen and in History.
    if restoreRetainedCleanup() {
      await awaitSettlement()
      await AppLogger.shared.log(
        "[TurnStorage] outcome=polisher_not_ready kept=previous_cleanup",
        level: .info, category: "FileImportCoordinator")
      return
    }
    // The turns' terminal outcome for a labeled import whose cleanup never starts (cloud
    // review of PR #2871, round 2): written now, raw, with the refusal as the outcome.
    await writeSpeakerFields(cleanupOutcome: .polisherNotReady)
  }

  /// Ends a run and, once its writes have settled, says so (#5613).
  private func finishRun(
    savingDocument: Bool, asrOutcome: TelemetryService.FileImportASROutcome?
  ) async {
    if let end = await settleRun(savingDocument: savingDocument, asrOutcome: asrOutcome) {
      announceRunEnd(end)
    }
  }

  /// **The ONE place a run ends.** Three paths reached the terminal before #2772 — an empty
  /// split, the end of the loop, and now a refused History write — and each wrote `phase`,
  /// `state` and `step` itself. Three copies of a terminal is three chances for the next one
  /// to forget the History write, which is precisely the defect this chunk exists to fix.
  ///
  /// `savingDocument` is false on exactly one path: the raw write was REFUSED, so there is no
  /// row to update and retrying here would repeat the write the run just stopped on.
  ///
  /// Returns nil when the run was stopped or replaced while it saved.
  private func settleRun(
    savingDocument: Bool, asrOutcome: TelemetryService.FileImportASROutcome?
  ) async -> RunEnd? {
    let generationAtFinish = generation
    var polishedSaveFailed = false
    // #4075 S1: the screen moves to Done only after these writes; until then this run's
    // result is not final for `DebugImportDoor` either.
    persistenceSettlingGeneration = generationAtFinish
    defer {
      if persistenceSettlingGeneration == generationAtFinish { persistenceSettlingGeneration = nil }
    }
    if savingDocument {
      // #2851 follow-up: the turns are written ONCE, here, carrying their cleaned words;
      // `savePolishedToHistory` then re-reads the live row and carries them forward.
      // #3903: kept BEFORE the write, with no suspension between them, so a Stop that lands
      // while the write waits restores THIS cleanup (Codex diff review). #4075 S1: that
      // write is now awaited, so the Stop's settlement compares History when it runs and
      // writes this cleanup's turns itself if the run's write has not landed; the run then
      // returns at the generation guard below. A failed merge still keeps it (§3.1: the
      // snapshot does not depend on History).
      if let historyID {
        retainedCleanup = RetainedCleanup(
          historyID: historyID, rawTranscript: rawTranscript,
          turnLayout: pendingSpeakerResult?.turns, parts: parts, pendingPieces: pendingPieces,
          configuration: runConfiguration)
      }
      await writeSpeakerFields(cleanupOutcome: .stored)
      guard generationAtFinish == generation, Task.isCancelled == false else { return nil }
      await savePolishedToHistory()
      guard generationAtFinish == generation, Task.isCancelled == false else { return nil }
      // #3069 (cloud review): `savePolishedToHistory` is best-effort and does not throw — it
      // records the failure in `historySaveFailure` and lets the raw transcript stand, which
      // is correct for the USER (nothing was lost). But that means `savingDocument == true`
      // alone cannot tell "the cleaned document saved" from "only the raw one did," and
      // reporting `.success` either way would hide a real write failure from us. Read the
      // property it just set, not the parameter, to know which one actually happened.
      polishedSaveFailed = historySaveFailure != nil
    }
    // #3069: `polish_outcome` only means something once the document is durable; a refused
    // raw save has no parts to summarize and reports history_save_failed with no polish claim.
    reportRunTelemetry(
      outcome: savingDocument && !polishedSaveFailed ? .success : .historySaveFailed,
      asrOutcome: asrOutcome,
      polishOutcome: savingDocument && !polishedSaveFailed ? summarizedPolishOutcome() : nil)
    phase = ""
    state = .finished
    step = .done
    return savingDocument && !polishedSaveFailed ? .ready : .needsAttention
  }

  // MARK: - History (#2772 finding 11)

  /// Writes the RAW words. Returns false when the write failed, and the caller must then NOT
  /// polish.
  ///
  /// **Raw first, and that ordering is the whole feature.** Saving only the finished document
  /// loses everything if the app dies during a forty-minute cleanup: the transcription has
  /// already run, the audio has already been released, and there is nothing left to redo it
  /// from. Saving the raw words costs one file write and makes the expensive half durable
  /// before the slow half starts.
  ///
  /// **A failure STOPS the run**, per the approved plan's failure table. Polishing into a
  /// document nobody can save is how a user loses words while watching a progress bar.
  ///
  /// #4075 S1: awaited. Returns nil when the run was stopped or replaced before it could
  /// submit; otherwise the save's real outcome. A save already submitted settles even if
  /// the run is stopped or replaced while it waits. Its outcome is a fact about the
  /// DOCUMENT it was for: a success still marks those raw words saved for the same stopped
  /// document, and nothing is applied to a file chosen since. A newer run on the same
  /// document keeps its own error and saved row.
  private func saveRawToHistory(generationAtStart: Int) async -> Bool? {
    guard let file, let configuration = runConfiguration else { return false }
    // Built ONCE. Every later write is this row plus what changed, so `createdAt` and the
    // transcription engine describe the recording rather than the moment of the write.
    if originalHistoryRow == nil {
      let attemptID = currentImportAttemptID ?? UUID()
      currentImportAttemptID = attemptID
      originalHistoryRow = Transcript(
        text: rawTranscript,
        language: engineReportedLanguage,
        duration: file.seconds,
        backendType: configuration.backendType,
        importedFileName: file.name,
        // #3147 PR3: the original's link, and the attempt this transcription is.
        sourceBookmark: file.sourceBookmark,
        sourceFingerprint: file.sourceFingerprint,
        importAttemptID: attemptID,
        // #5414: the model that wrote these words, and whether it stopped early. Every later
        // write is this row plus what changed, so both travel to the final write too.
        speechModelRaw: (runPlan?.choice.model ?? configuration.modelID)?.rawValue,
        incompleteRaw: runIncomplete?.rawValue)
    }
    guard let row = originalHistoryRow else { return false }
    guard generationAtStart == generation, !Task.isCancelled else { return nil }
    var failure: String?
    do {
      if let saveWithTiming = saveToHistoryWithTiming {
        try await saveWithTiming(row, retainedTimingSidecar)
      } else {
        try await saveToHistory(row)
      }
    } catch {
      failure = String(describing: error)
    }
    let sameDocument = originalHistoryRow?.id == row.id
    let newerRun = rawPrerequisite.generation != generationAtStart
    if sameDocument {
      if let failure {
        if !newerRun { historySaveFailure = failure }
      } else if !newerRun || savedHistoryRow == nil {
        savedHistoryRow = row
        if !newerRun { historySaveFailure = nil }
      }
    }
    #if DEBUG
      rawSaveDidSettleForTesting?(failure == nil)
    #endif
    return failure == nil
  }

  /// Updates the SAME row with the cleaned document.
  ///
  /// Best effort, unlike the raw save: by this point the words are already durable, so a
  /// failure costs the cleanup and not the transcript. It records the failure rather than
  /// letting the Done screen claim a write that did not happen.
  private func savePolishedToHistory() async {
    guard let historyID, rawIsSavedToHistory, let polished = polishedCandidate() else { return }
    await writePolished(polished, historyID: historyID, generationAtWrite: generation)
  }

  /// The row `savePolishedToHistory` writes for the document on screen, before the live
  /// row's speaker fields are carried onto it.
  private func polishedCandidate() -> Transcript? {
    guard let originalHistoryRow else { return nil }
    // Same question the Done header's credit asks, and the same answer: `wasPolished`, not
    // the frozen configuration. A row that credits an engine for a clean that never ran is
    // the on-screen defect, persisted.
    return originalHistoryRow.withImportResult(
      documentText,
      wasPolished: parts.contains(where: \.wasPolished),
      llmProvider: runConfiguration?.polishProvider.rawValue,
      llmModel: runConfiguration?.polishModel)
  }

  /// Writes a cleaned row for `historyID`, update-only. The saved row is read back from
  /// History, never the candidate, so a field History merged in is part of what counts as
  /// saved. Its outcome reaches the document only while that row is still on screen, and the
  /// failure notice only while no newer run began.
  private func writePolished(_ candidate: Transcript, historyID: UUID, generationAtWrite: Int)
    async
  {
    var polished = candidate
    // #2811, phase 4: `originalHistoryRow` is this coordinator's own cached snapshot, and
    // `withImportResult` never touches speaker fields — it carries whatever `originalHistoryRow`
    // already had forward VERBATIM. A rename (from either this wizard or History) or a
    // background turn-storage write landing on the live row AFTER this snapshot was taken
    // would otherwise be silently reverted by this write. Re-reading the live row and
    // carrying ITS speaker fields forward instead closes that gap regardless of which surface
    // wrote most recently (§3 Design "revised fix" — a single fix at the one place that
    // performs this write, not a per-writer patch).
    if let liveRow = currentHistoryRow(historyID) {
      polished = polished.carryingSpeakerFields(from: liveRow)
    }
    let outcome: Result<Bool, any Error>
    do {
      outcome = .success(try await updateHistoryRow(polished))
    } catch {
      outcome = .failure(error)
    }
    guard self.historyID == historyID else { return }
    switch outcome {
    case .success(false):
      // The user deleted this import from History while it was being cleaned. Their
      // deletion stands; the words are still on screen, and Copy and Save still work.
      // Nothing to record: `historyRowWasDeleted` reads History itself.
      return
    case .success(true):
      // A record that this write succeeded, for the deletion notice. Whether the screen is
      // saved is asked of History itself (`isSavedToHistory`).
      savedHistoryRow = polished
      if generation == generationAtWrite { historySaveFailure = nil }
    case .failure(let error):
      if generation == generationAtWrite {
        historySaveFailure = String(describing: error)
        requiredWriteFailedGeneration = generationAtWrite
      }
    }
  }

  /// When this document was made, from the History row the run created. The Done header
  /// dates the RECORDING with it; reading `Date()` there described today, so a transcript
  /// left open overnight relabelled itself. Found by Codex (#2772).
  var documentCreatedAt: Date? { originalHistoryRow?.createdAt }

  /// Whether WHAT IS ON SCREEN reached History.
  ///
  /// Compares the saved row's text to the displayed document rather than asking whether a
  /// write succeeded. Stopping after one cleaned part left both writes reporting success for
  /// a document that no longer matched either of them, and the badge said "Saved to History"
  /// over words that were not. Found by Codex.
  var isSavedToHistory: Bool {
    // A write that succeeded and a row that exists are different facts, and this asks the
    // second. See `historyRowExists`.
    // #4075 S1: History's current row is the authority, not a copy of what was sent: a
    // field History merged in is part of what counts as saved.
    guard savedHistoryRow != nil, let historyID, historyRowExists(historyID),
      let row = currentHistoryRow(historyID)
    else { return false }
    // When the screen is showing the raw words the right question is whether THOSE are
    // saved. Comparing display text alone raised a false alarm on a real sequence: finish a
    // cleanup, press Clean it again, stop before the first part. `parts` is empty so the
    // screen falls back to the raw transcript, while the saved row's display text is the
    // PREVIOUS cleaned version — a mismatch over words that are safely stored. Found by
    // Codex. The Show original words toggle is the same question asked by the user.
    if screenShowsRawWords { return row.text == rawTranscript }
    // #3903: a restored cleanup on screen is saved when History holds its turns (none left
    // unsaved) and its text and credit; the stopped-run shortcut below is about raw words.
    // #4075 S1: not before the restoration's own writes have settled.
    if showsRestoredCleanup {
      return !restorationPending && unsavedRestoredTurns == nil && historyHoldsDocument
    }
    // A stopped labeled document shows its turns RAW once the Stop's write LANDED (#2851
    // follow-up), so the question is then whether the raw words are saved. Until that write
    // lands, or if it failed, the screen still shows the partial cleaned document, and the
    // comparison below says truthfully that it is not saved (cloud review of PR #2898).
    if documentWasStopped, row.turns != nil {
      return row.text == rawTranscript
    }
    return row.displayText == documentText
  }

  /// What to tell the user when the document on screen is not the one in History, or nil when
  /// there is nothing to say.
  ///
  /// **Two different situations, and telling them apart is the point.** With the original
  /// safely stored, only this cleanup is at risk and the words themselves are not. With
  /// nothing stored at all, the words exist only on this screen. A single sentence for both
  /// would alarm the first user and under-warn the second.
  var historySaveNotice: String? {
    guard hasDocument, !isSavedToHistory else { return nil }
    // First, because the two below both tell the user to put something in History and this
    // user just took it out. Repeating "your original words are saved" over a row they
    // deleted would be the page describing what was CONFIGURED rather than what happened.
    if historyRowWasDeleted {
      return String(
        localized:
          "You deleted this from History, so it is not saved there. Copy or save it before you leave.",
        comment: "Transcribe a File: the user deleted this transcript from History.")
    }
    if rawIsSavedToHistory {
      return String(
        localized: """
          Your original words are saved to History. This cleaned version is not. Copy or save \
          it before you leave.
          """,
        comment: "Transcribe a File: the original is in History but the cleaned version is not.")
    }
    return String(
      localized: "Copy or save this transcript before starting over.",
      comment:
        "Transcribe a File, Done step: nothing was saved to History.")
  }

  /// True when NOTHING from this document reached History: the words exist only on this
  /// screen. Done says so in its heading (design review 2026-12-18).
  /// False for a row the user deleted (their choice) and for an original that is saved while
  /// only the cleanup is not, since those words are safe.
  var nothingSavedToHistory: Bool {
    hasDocument && !isSavedToHistory && !historyRowWasDeleted && !rawIsSavedToHistory
  }

  /// Whether New transcription (or the file's X) must ask first: some version of the document
  /// (the raw words or a cleanup in memory) would be lost, because History does not hold it.
  var startOverDiscardsUnsavedWork: Bool { hasUnsavedDocument }

  /// What the start-over question says: the cleaned version alone when the original is safe in
  /// History, otherwise the whole transcript.
  var discardWarning: String {
    rawIsSavedToHistory ? Self.cleanedVersionUnsavedWarning : Self.transcriptUnsavedWarning
  }

  static var transcriptUnsavedWarning: String {
    String(
      localized: "This transcript is not saved to History. Copy or save it first to keep it.",
      comment: "Transcribe a File: the question before clearing an unsaved transcript.")
  }

  static var cleanedVersionUnsavedWarning: String {
    String(
      localized:
        "The cleaned version is not saved to History. Show it, then copy or save it first to keep it.",
      comment:
        "Transcribe a File: the question before clearing a transcript whose original is saved but whose cleaned version is not.")
  }

}
