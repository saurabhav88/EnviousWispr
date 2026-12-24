import AppKit
import EnviousWisprCore
import EnviousWisprStorage
import Foundation

/// The drawing rules of the Transcripts tab (#3147 PR3 §3.5): what an imported transcript's short
/// card, full view and docked player say, decided from plain values so tests can read them.
///
/// **Copy never claims more than the app knows.** A missing, changed or unreadable original is
/// "unavailable", never "moved" or "verified"; a legacy row (no stored identity) asks before a
/// chosen file is adopted, and nothing says that file was checked (§17 R2).
enum HistoryTranscriptPresentation {

  // MARK: - Document identity

  /// What isolates one document's rename popovers and Marked up diffs: the row and its import
  /// attempt. Transcribe again with keeps the row id and mints a new attempt, so the replaced
  /// text starts with no open rename and no diffs of the old words.
  struct DocumentKey: Hashable, Sendable {
    let rowID: UUID
    let importAttemptID: UUID?

    init(_ row: Transcript) {
      rowID = row.id
      importAttemptID = row.importAttemptID
    }
  }

  // MARK: - Short card

  /// The facts a short card's footer line shows, in the order drawn (#4611: the Dictations
  /// footer's order): Recovered, Interrupted, the speech engine, the polish model, how many
  /// speakers ("2 speakers", as meeting cards show it; "1 speaker" for one voice, as the page's
  /// facts line does). The file name is the card's title, so it is not repeated here.
  enum Chip: Hashable, Sendable {
    case speakers(String)
    case recovered
    case interrupted
    /// AI polish ran; the model name when the row recorded one.
    case polish(model: String?)
    case backend(String)
  }

  static func chips(for row: Transcript) -> [Chip] {
    var chips: [Chip] = []
    // The legacy row's order: Recovered, then the verified-removal-only Interrupted.
    if row.isRecovered == true { chips.append(.recovered) }
    if row.inputDeviceWasRemoved == true { chips.append(.interrupted) }
    chips.append(.backend(row.backendType.displayName))
    if row.polishedText != nil { chips.append(.polish(model: polishModelName(row))) }
    if let count = speakerCount(row.speakerAnalysis, names: row.speakerNames?.count) {
      chips.append(.speakers(count))
    }
    return chips
  }

  static func chips(for summary: HistoryCatalog.Summary) -> [Chip] {
    var chips: [Chip] = []
    if summary.recovered == true { chips.append(.recovered) }
    if summary.interrupted == true { chips.append(.interrupted) }
    if let engine = summary.backendName { chips.append(.backend(engine)) }
    if summary.wasPolished == true { chips.append(.polish(model: polishModelName(summary.polishModel))) }
    if let count = speakerCount(summary.meetingAnalysis, names: nil) {
      chips.append(.speakers(count))
    }
    return chips
  }

  /// "2 speakers" from the stored analysis, the meeting card's wording
  /// (`MeetingsPresentation.speakers`); "1 speaker" for one voice (#4611 T4). A row with names
  /// but no analysis counts its names.
  static func speakerCount(_ analysis: TranscriptSpeakerAnalysis?, names: Int?) -> String? {
    speakerNumber(analysis, names: names).flatMap { MeetingsPresentation.speakers(.labeled(count: $0)) }
  }

  /// How many speakers `speakerCount` names: 1 for one voice, the analysis' count, else how many
  /// speakers carry a name; nil when unknown. The page offers who spoke and for how long from 2.
  static func speakerNumber(_ analysis: TranscriptSpeakerAnalysis?, names: Int?) -> Int? {
    switch analysis {
    case .single?: return 1
    case .labeled(let count)? where count > 0: return count
    default:
      guard let names, names > 0 else { return nil }
      return names
    }
  }

  /// The analysis a transcript's catalog summary keeps for its card: the row's own, or a count of
  /// its names when that analysis gives no count (an older import), so the card and the page say
  /// the same number.
  static func catalogSpeakerAnalysis(_ row: Transcript) -> TranscriptSpeakerAnalysis? {
    guard speakerNumber(row.speakerAnalysis, names: nil) == nil,
      let names = row.speakerNames?.count, names > 0
    else { return row.speakerAnalysis }
    return .labeled(count: names)
  }

  /// The card's title: the user's name for the import, else its file name, else the kind word.
  static func title(for row: Transcript) -> String {
    row.displayTitle ?? transcriptWord
  }

  /// "12:04": the source file's length on a footer line, the way a dictation's footer shows
  /// its recording's length; nil when unknown.
  static func footerClock(seconds: TimeInterval) -> String? {
    guard seconds > 0 else { return nil }
    return HistoryDictationPresentation.clock(seconds)
  }

  // MARK: - Original file

  /// What a card's footer and the full view know about the original file: whether it plays,
  /// and if not, why (the footer's Audio unavailable mark and the dock).
  enum SourceLine: Equatable, Sendable {
    /// Not looked up yet: nothing is drawn, so the card never flashes a wrong claim.
    case checking
    /// The original was found and plays.
    case plays
    /// No usable original; Locate original is offered.
    case unavailable(UnavailableReason)
    /// The row is gone.
    case removed
  }

  enum UnavailableReason: Equatable, Sendable {
    /// No link, it does not resolve, or the file is gone.
    case missing
    /// The linked file is not the one transcribed.
    case changed
    /// The file is there but could not be read.
    case unreadable
    /// An older transcript: a file is there, but nothing proves it is the original.
    case unproven
    /// The stored identity is from a newer version of the app.
    case unsupported
    /// The file was found but could not be opened for playback.
    case cannotPlay
  }

  /// The line for `state`. `playable` is whether a player was actually opened: an available
  /// original that could not be opened still says so instead of promising playback.
  static func sourceLine(state: ImportedSourceState?, playable: Bool) -> SourceLine {
    guard let state else { return .checking }
    switch state {
    case .available: return playable ? .plays : .unavailable(.cannotPlay)
    case .missing: return .unavailable(.missing)
    case .changed: return .unavailable(.changed)
    case .unreadable: return .unavailable(.unreadable)
    case .unverifiable: return playable ? .plays : .unavailable(.unproven)
    case .unsupportedIdentity: return .unavailable(.unsupported)
    case .removed: return .removed
    }
  }

  /// #4799: Show in Finder is offered only while the original plays: on a card a verified
  /// original, on the page and in its window one a player opened.
  static func offersShowInFinder(_ line: SourceLine) -> Bool { line == .plays }

  static var showInFinderLabel: String {
    String(
      localized: "Show in Finder",
      comment: "History transcript, More menu: shows the original audio or video file in Finder.")
  }

  /// The Show in Finder row, after Open in new window (or after Save in the transcript's own
  /// window); nil when the original does not play.
  @MainActor
  static func showInFinderItem(
    rowID: UUID, line: SourceLine, sources: any ImportedSourceAccessing
  ) -> HistoryMenuItem? {
    guard offersShowInFinder(line) else { return nil }
    return HistoryMenuItem(
      id: "show-in-finder", title: showInFinderLabel, systemImage: "folder",
      kind: .action {
        Task { await showOriginalInFinder(rowID: rowID, sources: sources) }
      })
  }

  /// Reveals the original only after a fresh identity check; true when it was shown. A
  /// missing, replaced or unverifiable original is not shown and nothing is said: the fresh
  /// look updates that row, so it shows Audio unavailable and Locate original instead.
  @MainActor
  @discardableResult
  static func showOriginalInFinder(
    rowID: UUID, sources: any ImportedSourceAccessing,
    reveal: @MainActor (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
  ) async -> Bool {
    guard case .available(let original) = await sources.freshState(for: rowID) else {
      return false
    }
    reveal(original.url)
    return true
  }

  /// Whether Locate original is offered for this line.
  static func offersLocate(_ line: SourceLine) -> Bool {
    if case .unavailable = line { return true }
    return false
  }

  /// The footer mark for an original that can't play (#4611); its reason is
  /// `unavailableLine`, shown on hover and read by VoiceOver.
  /// #4611 T7: the same words the transcript page's player card uses.
  static let unplayableLabel = LocalizedStringResource(
    "Audio unavailable",
    comment: "History transcript card footer: the original audio or video file can't play. Hover gives the reason.")

  /// One sentence per reason. "Unavailable", never a guessed cause such as "moved".
  static func unavailableLine(_ reason: UnavailableReason) -> String {
    switch reason {
    case .missing:
      String(
        localized: "Original file unavailable, so it can't play.",
        comment:
          "History transcript: the original audio or video file can't be found. No cause is claimed."
      )
    case .changed:
      String(
        localized: "Original file unavailable. The file there now is a different one.",
        comment:
          "History transcript: the file at the original's place is not the file that was transcribed."
      )
    case .unreadable:
      String(
        localized: "Original file unavailable. It can't be read right now.",
        comment: "History transcript: the original file is there but could not be read.")
    case .unproven:
      String(
        localized:
          "This older transcript can't confirm which file it came from.",
        comment:
          "History transcript: a transcript saved before the app stored file details; a file is there but nothing confirms it is the original."
      )
    case .unsupported:
      String(
        localized: "Original file unavailable. It was linked by a newer version of EnviousWispr.",
        comment:
          "History transcript: the stored file details come from a newer app version this one cannot read."
      )
    case .cannotPlay:
      String(
        localized: "Original file unavailable. It can't be opened for playback.",
        comment: "History transcript: the original file was found but could not be opened to play.")
    }
  }

  // MARK: - Locate original

  /// Whether Locate original must ask before adopting a chosen file: a legacy row stores no
  /// identity, so the app cannot check the file and the user decides.
  static func locateNeedsConfirmation(_ row: Transcript) -> Bool {
    row.sourceFingerprint == nil
  }

  /// What the user hears after Locate original, nil when the confirmation is asked next.
  static func relocationLine(_ outcome: ImportedRelocationOutcome) -> String? {
    switch outcome {
    case .linked:
      String(
        localized: "Original file linked. It plays again.",
        comment: "History transcript: Locate original linked the chosen file.")
    case .confirmationRequired:
      nil
    case .wrongFile:
      String(
        localized: "That isn't the file this transcript came from. Choose the original.",
        comment:
          "History transcript: Locate original refused a file that differs from the one transcribed."
      )
    case .stale:
      String(
        localized: "This transcript changed while you were choosing. Try again.",
        comment:
          "History transcript: Locate original was refused because the transcript's file link changed meanwhile."
      )
    case .removed:
      String(
        localized: "This transcript was deleted.",
        comment: "History transcript: the transcript was deleted while Locate original ran.")
    }
  }

  static var relocationFailedLine: String {
    String(
      localized: "Couldn't link that file. Try again.",
      comment: "History transcript: Locate original failed with an error.")
  }

  // MARK: - Header and plain fallback

  /// #5407: the recorded polish model as a person reads it ("GPT-6 Luna", "EG-1 Mini"). A catalog
  /// summary has no provider or size; the id alone then names the model.
  static func polishModelName(
    _ model: String?, provider: String? = nil, egOneSize: String? = nil
  ) -> String? {
    guard let model else { return nil }
    let engine = provider.flatMap(LLMProvider.init(rawValue:))
    if engine == .egOne {
      return PolishSetupSurfaceCopy.engineName(
        .egOne, egOneSize: egOneSize.flatMap(EGOneSize.init(rawValue:)))
    }
    return ModelDisplayName.name(for: model, provider: engine)
  }

  private static func polishModelName(_ row: Transcript) -> String? {
    polishModelName(
      row.llmModel, provider: row.llmProvider,
      egOneSize: row.historyPolishEGOneSize ?? row.metrics?.polishModelSize)
  }

  /// The full view's provenance facts: creation date and engine always; the polish model only
  /// from real polish provenance (polished text present and a model recorded).
  struct Provenance: Equatable, Sendable {
    let createdAt: Date
    let backend: String
    let polishModel: String?
    let aiPolished: Bool
  }

  static func provenance(for row: Transcript) -> Provenance {
    Provenance(
      createdAt: row.createdAt, backend: row.backendType.displayName,
      polishModel: row.polishedText != nil ? polishModelName(row) : nil,
      aiPolished: row.polishedText != nil)
  }

  /// `nil` and `[]` turns are the same "nothing turn-shaped" outcome.
  static func hasRenderableTurns(_ row: Transcript) -> Bool {
    guard let turns = row.turns else { return false }
    return !turns.isEmpty
  }

  /// The hint beside the view picker.
  static func viewHint(
    mode: FileImportCoordinator.DocumentView, playable: Bool, timesOn: Bool = false
  ) -> String {
    switch mode {
    case .original:
      String(
        localized: "What the speech engine wrote, before cleanup",
        comment: "History transcript: hint beside the Original view.")
    case .markedUp:
      String(
        localized: "Struck through: removed by cleanup. Highlighted: added.",
        comment: "History transcript: hint beside the Marked up view, explaining the marks.")
    case .cleaned:
      // #4611 T5: with Timestamps on, a turn's purple time plays from it; off, its play button.
      playable && timesOn
        ? String(
          localized: "Click a purple time to hear that part",
          comment:
            "History transcript: hint beside the Cleaned view when the original can play and turn times show.")
        : playable
        ? String(
          localized: "Click a turn's play button to hear that part",
          comment: "History transcript: hint beside the Cleaned view when the original can play.")
        : String(
          localized: "The cleaned-up transcript",
          comment: "History transcript: hint beside the Cleaned view when the original can't play.")
    }
  }

  // MARK: - Dock

  /// Fifteen seconds back or forward, kept inside the recording.
  static func skip(from positionMs: Int, by deltaMs: Int, durationMs: Int) -> Int {
    min(max(0, positionMs + deltaMs), max(0, durationMs))
  }

  static let skipMs = 15_000

  /// "1×", "1.25×", "0.75×": the speed as the menu and its button show it.
  static func rateLabel(_ rate: Float) -> String {
    let formatter = NumberFormatter()
    formatter.minimumFractionDigits = 0
    formatter.maximumFractionDigits = 2
    formatter.minimumIntegerDigits = 1
    let number = formatter.string(from: NSNumber(value: rate)) ?? "\(rate)"
    return "\(number)×"
  }

  /// What the main button does now.
  enum PlayAction: Equatable, Sendable {
    case play, pause, replay
  }

  static func playAction(for state: MeetingPlaybackController.State) -> PlayAction {
    switch state {
    case .starting, .playing: .pause
    case .finished: .replay
    case .idle, .paused, .unavailable: .play
    }
  }

  static func playLabel(_ action: PlayAction) -> String {
    switch action {
    case .play:
      String(localized: "Play", comment: "History transcript dock: plays the original file.")
    case .pause:
      String(localized: "Pause", comment: "History transcript dock: pauses the original file.")
    case .replay:
      String(
        localized: "Play again from the start",
        comment: "History transcript dock: the original finished; plays it again from the start.")
    }
  }

  static func playSymbol(_ action: PlayAction) -> String {
    switch action {
    case .play: "play.fill"
    case .pause: "pause.fill"
    case .replay: "arrow.counterclockwise"
    }
  }

  /// #5634: what stands in the middle of a video's picture while it stands still, because a still
  /// picture alone does not say that a press plays it. Nil while it runs, and with nothing to play.
  static func stillPictureSymbol(for state: MeetingPlaybackController.State) -> String? {
    switch state {
    case .starting, .playing, .unavailable: nil
    case .idle, .paused, .finished: playSymbol(playAction(for: state))
    }
  }

  /// Whether a fresh, deletion-fenced lookup needs a new player: none yet, another file, or a
  /// player a deletion or read failure stopped for good.
  @MainActor static func needsNewPlayer(
    current: MeetingPlaybackController?, currentSource: ResolvedImportedSource?,
    resolved: ResolvedImportedSource
  ) -> Bool {
    guard let current else { return true }
    return currentSource != resolved || current.state == .unavailable
  }

  /// #4808: where a transcript's player was, for the file it played.
  struct PlaybackPlace: Equatable {
    let rowID: UUID
    let identity: ImportedSourceIdentity
    let positionMs: Int
    let playing: Bool
  }

  /// #4808: what a new player takes over from the place before it.
  struct PlaybackCarryOver: Equatable {
    let positionMs: Int
    let resume: Bool
  }

  /// The place of a player that has one (playback was requested or a place was set); nil for no
  /// player, or one never played or moved. A player that was playing one speaker counts as not
  /// playing: a new player knows no stretches, so it would play on into the next person.
  @MainActor static func place(
    of player: MeetingPlaybackController?, source: ResolvedImportedSource?
  ) -> PlaybackPlace? {
    guard let player, let source, player.hasPosition else { return nil }
    return PlaybackPlace(
      rowID: source.rowID, identity: source.identity, positionMs: player.positionMs,
      playing: player.state == .playing && player.ranges == nil)
  }

  /// #4808: the same verified original (same row, same fingerprint) keeps its place wherever it
  /// now is: moved and found again, located again, or a failed player rebuilt. The live player's
  /// place wins over a retained one, and only a live player that is playing resumes. Another row
  /// or another file starts fresh.
  static func carryOver(
    live: PlaybackPlace?, retained: PlaybackPlace?, to resolved: ResolvedImportedSource
  ) -> PlaybackCarryOver? {
    guard let place = live ?? retained, place.rowID == resolved.rowID,
      place.identity == resolved.identity
    else { return nil }
    return PlaybackCarryOver(positionMs: place.positionMs, resume: live != nil && place.playing)
  }

  /// Applies a carry-over to a freshly built player: seek, then play when it was playing.
  @MainActor static func apply(_ carry: PlaybackCarryOver?, to player: MeetingPlaybackController) {
    guard let carry else { return }
    player.seek(toMs: carry.positionMs)
    if carry.resume { player.play() }
  }

  // MARK: - Transcribe again with

  /// The line shown for a row's Transcribe again with job; nil when nothing is worth saying.
  /// `now` only matters for a model that reports no percentage: its line shows the time so far.
  static func retranscriptionLine(_ state: ImportedRetranscriptionState, now: Date = Date())
    -> String?
  {
    switch state {
    case .idle:
      return nil
    case .running(let progress):
      return runningLine(progress, now: now)
    case .cancelling:
      return String(
        localized: "Stopping…",
        comment: "History transcript: Transcribe again with is being cancelled.")
    case .finished(let outcome):
      return outcomeLine(outcome)
    }
  }

  /// Capability decides the form, never "no report yet": a model that reports progress shows a
  /// percentage (0% before its first report), one that does not shows the time passed.
  static func runningLine(_ progress: ImportedRetranscriptionProgress, now: Date) -> String {
    let name = progress.modelTitle
    guard progress.model.reportsTranscriptionProgress else {
      let elapsed = elapsedText(since: progress.startedAt, now: now)
      return String(
        localized: "Transcribing again with \(name)… \(elapsed)",
        comment:
          "History, Transcribe again with: progress when the model reports no percentage. 1: model name, 2: time so far, such as 44 sec."
      )
    }
    let percent = Int((min(max(progress.fraction ?? 0, 0), 1) * 100).rounded(.down))
    return String(
      localized: "Transcribing again with \(name)… \(percent)%",
      comment: "History, Transcribe again with: progress. 1: model name, 2: percentage.")
  }

  /// The time passed, such as 44 sec or 1 min, 3 sec. A clock that went backwards reads 0 s.
  static func elapsedText(since start: Date, now: Date) -> String {
    let seconds = max(0, Int(now.timeIntervalSince(start).rounded(.down)))
    return Duration.seconds(seconds).formatted(
      .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
  }

  /// Under the progress line: which model the text below still comes from. The row's stored
  /// model name, else the family name of its engine (an older row stores only the engine).
  static func stillFromLine(_ row: Transcript) -> String {
    let name = row.speechModel?.displayName ?? row.backendType.displayName
    return String(
      localized: "The text below is still from \(name).",
      comment:
        "History, Transcribe again with: under the progress line. %@ is the model the shown text came from."
    )
  }

  /// The menu row of a model that is not on this Mac (shown dimmed).
  static func notDownloadedTitle(_ title: String) -> String {
    String(
      localized: "\(title) (not downloaded)",
      comment:
        "History, Transcribe again with: a model that is not on this Mac; dimmed. %@ is a model name."
    )
  }

  /// The box that asks before a model that does not know the file's language starts.
  struct MismatchBox: Equatable {
    let title: String
    let message: String
    /// The ready model that knows the language, or nil when none is.
    let other: SpeechModelID?
    /// "Use {other}", or nil: there is no "use anyway".
    let useOtherTitle: String?
  }

  /// The titles are the menu's own ("Parakeet Ultra"), so the box names what was picked.
  static func mismatchBox(
    _ question: SpeechLanguageQuestion, modelTitle model: String, otherTitle: String?,
    isMeeting: Bool = false
  ) -> MismatchBox {
    let language = LanguageCatalog.entry(for: question.languageCode).nameInSentence
    let title = String(
      localized: "\(model) does not know \(language)",
      comment:
        "Speech model list: title of the box before switching to a model that cannot transcribe the chosen language. The first %@ is a model name, the second a language name."
    )
    let message =
      isMeeting
      ? String(
        localized:
          "Transcript language is set to \(language). The new text would be wrong, so nothing was changed.",
        comment:
          "History, Transcribe again with: box when the model does not know the language set for EnviousMeet. Transcript language is an in-app label; %@ is a language name."
      )
      : String(
        localized:
          "This file is in \(language). The new text would be wrong, so nothing was changed.",
        comment:
          "History, Transcribe again with: box when the model cannot transcribe the file's language. %@ is a language name."
      )
    let use = otherTitle.map {
      String(
        localized: "Use \($0)",
        comment: "Speech model list: switches to the named model. %@ is a model name.")
    }
    return MismatchBox(
      title: title, message: message, other: otherTitle == nil ? nil : question.other,
      useOtherTitle: use)
  }

  static func outcomeLine(_ outcome: ImportedRetranscriptionOutcome) -> String {
    switch outcome {
    case .replaced:
      String(
        localized: "Transcribed again. The new text replaced the old one.",
        comment: "History transcript: Transcribe again with finished and replaced the text.")
    case .busy:
      String(
        localized: "Another file is being transcribed. Try again when it finishes.",
        comment:
          "History transcript: Transcribe again with could not start because another file transcription runs."
      )
    case .sourceUnavailable:
      String(
        localized: "The original file is unavailable, so it can't be transcribed again.",
        comment:
          "History transcript: Transcribe again with needs the original file, which is unavailable."
      )
    case .stale:
      String(
        localized: "This transcript changed meanwhile, so nothing was replaced. Try again.",
        comment:
          "History transcript: Transcribe again with was refused because the transcript changed or was deleted."
      )
    case .cancelled:
      String(
        localized: "Stopped. The transcript wasn't changed.",
        comment: "History transcript: Transcribe again with was cancelled.")
    case .failed:
      String(
        localized: "Couldn't transcribe again. The transcript wasn't changed.",
        comment: "History transcript: Transcribe again with failed.")
    }
  }

  /// Whether a job for the row is in progress (running or stopping).
  static func isBusy(_ state: ImportedRetranscriptionState) -> Bool {
    switch state {
    case .running, .cancelling: true
    case .idle, .finished: false
    }
  }

  /// Whether a finished line is an error the user should notice.
  static func isFailure(_ state: ImportedRetranscriptionState) -> Bool {
    guard case .finished(let outcome) = state else { return false }
    return outcome != .replaced && outcome != .cancelled
  }

  // MARK: - Words

  static var transcriptWord: String {
    String(
      localized: "Transcript",
      comment:
        "History detail title for a row made with Transcribe a File. Also the default file name when saving it."
    )
  }
}
