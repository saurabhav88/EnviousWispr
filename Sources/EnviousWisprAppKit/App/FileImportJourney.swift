import EnviousWisprServices
import Foundation

/// #5498: what one Transcribe a File attempt did, gathered from points `FileImportCoordinator`
/// and its view already reach, and sent once, as `file_import_journey`, when the attempt ends.
/// Observation only: nothing here changes what the wizard does.
///
/// An attempt is one file pick (picker, drop or Share), plus any screen visits made before
/// it. It ends when another file is picked, at New transcription, or when the app quits. A
/// screen visit with no pick is an attempt of its own, sent at quit.
struct FileImportJourney: Sendable {
  enum Source: String, Sendable {
    case file
    case shared
  }

  /// What a pending run request was: Start (or Try again) or Clean it again.
  enum RequestKind: Equatable, Sendable {
    case start
    case repolish
  }

  /// False when usage metrics were off at any point during this attempt: its row is never
  /// sent, even if sharing is back on when the attempt ends.
  var mayEmit = true
  private(set) var screenOpens = 0
  private(set) var source: Source?
  private(set) var fileReadyAt: Date?
  var fileReady: Bool { fileReadyAt != nil }
  private(set) var uploadRefusal: String?
  private(set) var furthestStep: FileImportCoordinator.Step = .upload
  private(set) var backMoves = 0
  private(set) var polishSeconds: Double = 0
  /// When the current on-screen visit to the AI polish page began; nil while it is not visible.
  private var polishVisibleSince: Date?
  /// What the chosen polish engine still needs right now, from the view.
  private var polishBlockNow: String?
  private(set) var polishBlocked: String?
  private(set) var polishChangedInWizard = false
  /// Its value when the AI polish page opened, which Cancel puts back with the choice.
  private var polishChangedOnOpening = false
  private(set) var startRequests = 0
  private(set) var starts = 0
  private(set) var repolishes = 0
  private(set) var firstStartPressedAt: Date?
  private(set) var polishFollowsDictation: Bool?
  /// The request awaiting admission, with its press time; cleared by admission or refusal.
  private(set) var pending: (kind: RequestKind, pressedAt: Date)?
  private(set) var lastStartRefusal: String?
  private(set) var stopped = false
  private(set) var resultAvailable = false
  private(set) var copyPresses = 0
  private(set) var savesTxt = 0
  private(set) var savesSrt = 0
  private(set) var savesVtt = 0
  /// #5613: whether the "your file is ready" card was shown for this attempt, and opened.
  enum FinishedCard: String, Sendable { case none, shown, opened }
  private(set) var finishedCard: FinishedCard = .none
  private(set) var playedAudio = false

  /// Nothing happened worth a row: the screen never appeared and no file was picked.
  var isEmpty: Bool { screenOpens == 0 && source == nil }

  /// A file was picked in this attempt, so the next pick starts a new attempt.
  var hasPick: Bool { source != nil }

  mutating func noteScreenOpened() { screenOpens += 1 }

  mutating func notePicked(_ source: Source) { self.source = source }

  mutating func noteFileReady(at now: Date) { fileReadyAt = now }

  /// `step` moved from `old` to `new`.
  mutating func noteStep(from old: FileImportCoordinator.Step, to new: FileImportCoordinator.Step) {
    guard old != new else { return }
    if new.rawValue > furthestStep.rawValue { furthestStep = new }
  }

  /// The AI polish page came on screen or left it (another page, another step, or the window).
  mutating func notePolishPage(onScreen: Bool, at now: Date) {
    updatePolishClock(onVisiblePolish: onScreen, at: now)
  }

  /// An opened card stays opened, whatever hides it later.
  mutating func noteFinishedCard(_ event: FinishedCard) {
    if finishedCard != .opened { finishedCard = event }
  }

  mutating func notePlayedAudio() { playedAudio = true }

  mutating func notePolishBlock(_ category: String?) { polishBlockNow = category }

  mutating func notePolishPageOpened() { polishChangedOnOpening = polishChangedInWizard }

  mutating func notePolishChoiceChanged() { polishChangedInWizard = true }

  mutating func notePolishCancelled() { polishChangedInWizard = polishChangedOnOpening }

  /// A backward move the user asked for (Back, the step bar, Change on Done).
  mutating func noteBackMove() { backMoves += 1 }

  /// The user asked for a run (Start, Try again, Clean it again). Not yet admitted.
  mutating func noteRequest(_ kind: RequestKind, at now: Date) {
    if kind == .start { startRequests += 1 }
    pending = (kind, now)
  }

  /// The pending request was admitted: the engine is claimed and the settings frozen.
  mutating func noteAdmitted(followsDictation: Bool) {
    guard let pending else { return }
    self.pending = nil
    switch pending.kind {
    case .start:
      starts += 1
      if firstStartPressedAt == nil {
        firstStartPressedAt = pending.pressedAt
        polishFollowsDictation = followsDictation
      }
    case .repolish:
      repolishes += 1
    }
  }

  /// A refusal shown to the user. Before admission of a pending request it refused the
  /// START; with no file in hand and none pending it refused the FILE. A refusal after
  /// admission is a run outcome, which `file_import_completed` owns, so it is not kept here.
  mutating func noteRefusal(_ category: String) {
    if pending != nil {
      pending = nil
      lastStartRefusal = category
    } else if !fileReady {
      uploadRefusal = category
    }
  }

  mutating func noteStopped() {
    stopped = true
    pending = nil
  }
  mutating func noteResultAvailable() { resultAvailable = true }
  mutating func noteCopyPressed() { copyPresses += 1 }

  /// A confirmed save, classified by the written file's extension only. The name is never kept.
  mutating func noteSaved(fileName: String) {
    switch (fileName as NSString).pathExtension.lowercased() {
    case "srt": savesSrt += 1
    case "vtt": savesVtt += 1
    default: savesTxt += 1
    }
  }

  /// The row for this attempt, closing an on-screen Polish visit at `now`.
  func summary(
    end: TelemetryService.FileImportJourneySummary.End, now: Date
  ) -> TelemetryService.FileImportJourneySummary {
    var closed = self
    closed.updatePolishClock(onVisiblePolish: false, at: now)
    let startSeconds: Double? =
      if let pressed = closed.firstStartPressedAt, let ready = closed.fileReadyAt {
        max(0, pressed.timeIntervalSince(ready))
      } else {
        nil
      }
    return TelemetryService.FileImportJourneySummary(
      end: end, source: closed.source?.rawValue, screenOpens: closed.screenOpens,
      fileReady: closed.fileReady, uploadRefusal: closed.uploadRefusal,
      furthestStep: closed.furthestStep.telemetryName, backMoves: closed.backMoves,
      polishSeconds: closed.polishSeconds, polishBlocked: closed.polishBlocked,
      polishChangedInWizard: closed.polishChangedInWizard,
      startRequests: closed.startRequests, starts: closed.starts, startSeconds: startSeconds,
      polishFollowsDictation: closed.polishFollowsDictation, repolishes: closed.repolishes,
      lastStartRefusal: closed.lastStartRefusal, stopped: closed.stopped,
      resultAvailable: closed.resultAvailable, copyPresses: closed.copyPresses,
      savesTxt: closed.savesTxt, savesSrt: closed.savesSrt, savesVtt: closed.savesVtt,
      finishedCard: closed.finishedCard.rawValue, playedAudio: closed.playedAudio)
  }

  /// Runs the polish clock only while the AI polish page is really on screen. A visit that
  /// ends while the engine still needs something records what.
  private mutating func updatePolishClock(onVisiblePolish: Bool, at now: Date) {
    if let since = polishVisibleSince, !onVisiblePolish {
      polishSeconds += max(0, now.timeIntervalSince(since))
      polishVisibleSince = nil
      if let polishBlockNow { polishBlocked = polishBlockNow }
    } else if polishVisibleSince == nil, onVisiblePolish {
      polishVisibleSince = now
    }
  }
}

extension FileImportCoordinator.Step {
  /// The step's stable name in `file_import_journey.furthest_step`. Never the localized title.
  var telemetryName: String {
    switch self {
    case .upload: "upload"
    case .setUp: "setup"
    case .working: "working"
    case .done: "done"
    }
  }
}

extension FileImportCoordinator.FileImportRejection {
  /// The refusal's category in `file_import_journey`. `failed`'s message is never sent.
  var telemetryCategory: String {
    switch self {
    case .cannotRead: "cannot_read"
    case .noAudio: "no_audio"
    case .noSpeechFound: "no_speech_found"
    case .engineBusy: "engine_busy"
    case .engineNotInstalled: "engine_not_installed"
    case .engineNotReady: "engine_not_ready"
    case .engineRequiresExplicitRetry: "engine_requires_explicit_retry"
    case .polisherNotReady: "polisher_not_ready"
    case .failed: "failed"
    }
  }
}

extension FileImportPolishReadiness {
  /// The polish blocker's category in `file_import_journey.polish_blocked`, nil when ready.
  var telemetryCategory: String? {
    switch self {
    case .ready: nil
    case .blocked(.needsSetup): "needs_setup"
    case .blocked(.checking): "checking"
    case .blocked(.downloading): "downloading"
    case .blocked(.couldNotCheckKey): "could_not_check_key"
    case .blocked(.availabilityUnconfirmed): "availability_unconfirmed"
    case .blocked(.unsavedKey): "unsaved_key"
    }
  }
}
