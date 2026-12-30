import EnviousWisprCore
import EnviousWisprLivePreview
import EnviousWisprPipeline
import EnviousWisprPostProcessing
import Foundation

/// What EnviousMeet's views and the menu bar show, from `MeetingCoordinator`'s state (#3972
/// §3.8, R20). Pure: every decision the views make about copy, status and which action is
/// offered lives here, so it is tested without a window. Copy rules: no accuracy claims, and
/// "call sound" is described as what the Mac plays.
enum MeetingsPresentation {
  // MARK: - Recorder

  // MARK: - Invited people (#4286)

  /// The detail's "Invited: …" line from the meeting's saved facts, or nil when no invited
  /// person can be named. Names as the invite spells them, an email when there is no name.
  /// An invitation says nothing about who attended or spoke.
  static func invitedLine(_ context: MeetingContext?) -> String? {
    let names = MeetingParticipants.resolve(attendees: context?.attendees ?? [])
      .compactMap { $0.name ?? $0.email }
    guard !names.isEmpty else { return nil }
    let list = names.formatted(.list(type: .and))
    return String(
      localized: "Invited: \(list)",
      comment: "History, a meeting: the people invited to its calendar event, under its title.")
  }

  // MARK: - Export (R38)

  /// A saved meeting: its visible transcript, then the user's notes under their own heading
  /// when there are any.
  static func exportDocument(transcript: String, notes: String) -> String {
    guard !notes.isEmpty else { return transcript }
    let heading = String(
      localized: "Notes", comment: "History, a meeting: the tab with the user's own notes.")
    return transcript + "\n\n" + heading + "\n\n" + notes + "\n"
  }

  // MARK: - Live words (R42, R52)

  /// #4355 PR C: one header and its text in the live words: consecutive text of the same
  /// speaker shares one block. Each run keeps its source line's identity and kind.
  struct LiveBlock: Identifiable, Equatable {
    struct Run: Identifiable, Equatable {
      let id: String
      /// The live line this run's text came from.
      let lineID: String
      let text: String
      let kind: LiveWordsAssembler.Line.Kind
      let speaker: LiveWordsAssembler.LiveSpeakerKey
      let startMs: Int
    }
    let id: String
    let speaker: LiveWordsAssembler.LiveSpeakerKey
    let startMs: Int
    var runs: [Run]
  }

  /// Splits each live line into runs of one speaker, piece by piece (never by the line's
  /// combined span), then joins consecutive runs of the same speaker into blocks. Every piece's
  /// text appears exactly once, in order.
  static func liveBlocks(
    _ lines: [LiveWordsAssembler.Line], labels: MeetingLiveSpeakerLabels
  ) -> [LiveBlock] {
    var blocks: [LiveBlock] = []
    for line in lines {
      var runStart = 0
      var current: (key: LiveWordsAssembler.LiveSpeakerKey, text: String, startMs: Int)?
      func flush() {
        guard let run = current else { return }
        let text = run.text.trimmingCharacters(in: .whitespacesAndNewlines)
        current = nil
        guard !text.isEmpty else { return }
        let item = LiveBlock.Run(
          id: "\(line.id)#\(runStart)", lineID: line.id, text: text, kind: line.kind,
          speaker: run.key, startMs: run.startMs)
        if let last = blocks.indices.last, blocks[last].speaker == run.key {
          blocks[last].runs.append(item)
        } else {
          blocks.append(
            LiveBlock(id: item.id, speaker: run.key, startMs: run.startMs, runs: [item]))
        }
      }
      for (index, piece) in line.pieces.enumerated() {
        let key = labels.key(for: piece, track: line.track)
        if let run = current, run.key == key {
          current?.text += piece.text
        } else {
          flush()
          runStart = index
          current = (key, piece.text, runStartMs(piece, line: line))
        }
      }
      flush()
    }
    return blocks
  }

  /// One row of the live words: ONE live line, keyed by the line's identity, so regrouping
  /// never removes or reparents a line's text (merging or splitting runs only changes headers).
  /// `header` is the block header above the row when the line opens a block; a speaker change
  /// inside the line is a `segments` entry with its own header, drawn inside the row's text.
  struct LiveRow: Identifiable, Equatable {
    struct Header: Equatable {
      let speaker: LiveWordsAssembler.LiveSpeakerKey
      let startMs: Int
    }
    struct Segment: Equatable {
      /// Nil when the segment continues the block above.
      let header: Header?
      let run: LiveBlock.Run
      var text: String { run.text }

      var quote: LiveBlock.Run? { run.kind == .confirmed ? run : nil }
    }
    let id: String
    let kind: LiveWordsAssembler.Line.Kind
    let header: Header?
    let segments: [Segment]
  }

  static func liveRows(_ blocks: [LiveBlock]) -> [LiveRow] {
    var rows: [LiveRow] = []
    var lineID: String?
    var kind: LiveWordsAssembler.Line.Kind = .confirmed
    var header: LiveRow.Header?
    var segments: [LiveRow.Segment] = []
    func flush() {
      guard let id = lineID else { return }
      rows.append(LiveRow(id: id, kind: kind, header: header, segments: segments))
    }
    for block in blocks {
      for (index, run) in block.runs.enumerated() {
        let opens =
          index == 0 ? LiveRow.Header(speaker: block.speaker, startMs: block.startMs) : nil
        if run.lineID != lineID {
          flush()
          lineID = run.lineID
          kind = run.kind
          header = opens
          segments = [LiveRow.Segment(header: nil, run: run)]
        } else {
          segments.append(LiveRow.Segment(header: opens, run: run))
        }
      }
    }
    flush()
    // #5749: keep finalized/uncertain rows in chronological order and pin active provisional
    // rows (preserving each track's own id) separately at the bottom so concurrent mic and call
    // speech never jump behind each other's committed lines.
    let settled = rows.filter { $0.kind != .provisional }
    let provisional = rows.filter { $0.kind == .provisional }
    return settled + provisional
  }

  /// When a run starts: its first piece's written audio position, so a later speaker in a long
  /// line is not stamped with the line's start. Never before the line's own start (written
  /// positions can trail the meeting clock after a capture gap); untimed pieces use the line's.
  private static func runStartMs(_ piece: MeetingTimedPiece, line: LiveWordsAssembler.Line) -> Int {
    guard let span = piece.span else { return line.startMs }
    return max(line.startMs, MeetingTranscriptionJob.ms(span.startSample))
  }

  /// A live block's header: "You", the call app's name for the speaker (`names`, by number),
  /// "Speaker N", or "Speaker" while unresolved.
  static func liveSpeakerHeader(
    _ key: LiveWordsAssembler.LiveSpeakerKey, names: [Int: String] = [:]
  ) -> String {
    switch key {
    case .you:
      return String(localized: "You", comment: "EnviousMeet: the microphone level meter's label.")
    case .remote(let number):
      if let value = Int(number), let name = names[value] { return name }
      return String(
        localized: "Speaker \(number)",
        comment:
          "History, Live Preview of a recording meeting: header of words one separated call voice said, numbered by first appearance, such as Speaker 2."
      )
    case .unresolved:
      return String(
        localized: "Speaker",
        comment:
          "History, Live Preview of a recording meeting: header of call words not yet given to one voice."
      )
    }
  }

  /// The accessibility announcement when settled live text moved under its speakers.
  static var liveSpeakersUpdated: String {
    String(
      localized: "Speaker labels updated.",
      comment:
        "VoiceOver announcement while a meeting records: some live call text was just placed under its speaker's header."
    )
  }

  /// The live words' label: the microphone is the user, the call track is the call.
  static func liveSpeaker(_ track: MeetingTrackKind) -> String {
    switch track {
    case .microphone:
      return String(localized: "You", comment: "EnviousMeet: the microphone level meter's label.")
    case .callSound:
      return String(
        localized: "Call",
        comment:
          "History, Live Preview of a recording meeting: words heard in the sound the Mac plays.")
    }
  }

  /// What the live words are and how each track is doing, one sentence each (#3973): words
  /// appear as people speak; a track that is off or stopped says why; skipped live audio is
  /// named. The full transcript, with speakers, comes after the meeting. Echo is not mentioned
  /// (#4355 PR B, founder 2026-11-04): the microphone is cleaned while recording, and whether the
  /// final pass hides repeated call words (raw microphone only) is not known until it runs; the
  /// finished transcript's own echo toggle shows what it hid.
  ///
  /// `recordingEnded`: the kept words after Stop, until the transcript replaces them. Nothing
  /// then promises more words or a recording that goes on.
  static func liveStatusLines(
    _ live: MeetingLiveWords.Transcript, recordingEnded: Bool = false
  ) -> [String] {
    var lines = [
      recordingEnded
        ? String(
          localized:
            "Live Preview text from the recording. The full transcript replaces it when it is ready.",
          comment:
            "History, a stopped meeting: the Live Preview kept until its transcript is ready.")
        : String(
          localized: "Live Preview, as people speak. The full transcript comes after the meeting.",
          comment: "History, a recording meeting: what the Live Preview are.")
    ]
    if live.appleStandingIn {
      lines.append(
        recordingEnded
          ? String(
            localized:
              "Apple showed Live Preview because the Universal engine was not downloaded yet.",
            comment:
              "History, a stopped meeting: Universal was chosen for Live Preview but not downloaded, so Apple's speech recognition showed the words instead."
          )
          : String(
            localized: "Apple is showing Live Preview until the Universal engine is downloaded.",
            comment:
              "History, a recording meeting: Universal is chosen for Live Preview but not downloaded yet, so Apple's speech recognition shows the words meanwhile."
          ))
    }
    for track in MeetingTrackKind.allCases {
      guard let state = live.tracks[track],
        let line = trackLine(track, state.status, recordingEnded: recordingEnded),
        !lines.contains(line)
      else { continue }
      lines.append(line)
    }
    if live.tracks.values.contains(where: \.droppedAudio) {
      lines.append(
        String(
          localized:
            "Some Live Preview text was skipped. The full transcript comes after the meeting.",
          comment: "History, a meeting: some audio did not reach the Live Preview."))
    }
    return lines
  }

  /// What the live words card says when it has no lines: "No words yet." only while recording
  /// and a track can still bring words; after Stop, that none were heard; nil when every track
  /// is off or stopped (its status line already says why).
  static func emptyLiveWords(_ live: MeetingLiveWords.Transcript, recordingEnded: Bool = false)
    -> String?
  {
    guard live.lines.isEmpty else { return nil }
    if recordingEnded {
      return String(
        localized: "Live Preview heard no words.",
        comment: "History, a stopped meeting: the Live Preview had no lines.")
    }
    guard live.tracks.values.contains(where: { $0.status == .starting || $0.status == .running })
    else { return nil }
    return String(
      localized: "No words yet.",
      comment: "History, a recording meeting: no Live Preview have been heard yet.")
  }

  /// Why a track shows no live words, or nil when it is starting or running (or, after Stop,
  /// was). After Stop the sentences describe what happened, never what is still going on.
  static func trackLine(
    _ track: MeetingTrackKind, _ status: MeetingLiveWords.Status, recordingEnded: Bool = false
  ) -> String? {
    let name = liveSpeaker(track)
    switch status {
    case .starting, .running, .off(.notCaptured):
      return nil
    case .off(.notSetUp) where recordingEnded:
      return String(
        localized: "Live Preview was not set up for this meeting.",
        comment: "History, a stopped meeting: no Live Preview engine was chosen when it started.")
    case .off(.notSetUp):
      return String(
        localized:
          "Live Preview is not set up. Choose an engine in EnviousMeet settings, Transcription, Live Preview.",
        comment: "History, a recording meeting: no Live Preview engine and language are chosen yet."
      )
    case .off(.engineNotDownloaded(.apple, let language)) where recordingEnded:
      return String(
        localized: "Live Preview needed Apple's \(language) model, which was not downloaded.",
        comment:
          "History, a stopped meeting: Apple's meeting speech model for the chosen language was missing. The placeholder is a language name."
      )
    case .off(.engineNotDownloaded(.apple, let language)):
      return String(
        localized:
          "Live Preview needs Apple's \(language) model. Download it in EnviousMeet settings, Transcription, Live Preview.",
        comment:
          "History, a recording meeting: Apple's meeting speech model for the chosen language is not downloaded. The placeholder is a language name."
      )
    case .off(.engineNotDownloaded(.universal, _)) where recordingEnded:
      return String(
        localized: "Live Preview needed the Universal engine, which was not downloaded.",
        comment:
          "History, a stopped meeting: the Universal engine chosen for Live Preview was not downloaded."
      )
    case .off(.engineNotDownloaded(.universal, _)):
      return String(
        localized:
          "Live Preview needs the Universal engine. Download it in EnviousMeet settings, Transcription, Live Preview.",
        comment:
          "History, a recording meeting: the Universal engine chosen for Live Preview is not downloaded."
      )
    case .off(.previousStillClosing) where recordingEnded:
      return String(
        localized: "Live Preview was not available for this meeting.",
        comment: "History, a stopped meeting: Live Preview did not run for it.")
    case .off(.previousStillClosing):
      return String(
        localized: "Live Preview is off for this meeting while the last one finishes closing.",
        comment:
          "History, a recording meeting: the previous meeting's Live Preview are still closing.")
    case .off(.couldNotStart), .off(.unavailable):
      return String(
        localized: "Live Preview is not available for this meeting.",
        comment: "History, a recording meeting: Live Preview could not start.")
    case .off(.modelBeingRemoved), .stopped(.modelRemoved):
      return recordingEnded
        ? String(
          localized: "Live Preview stopped while the Universal engine was being removed.",
          comment:
            "History, a stopped meeting: Live Preview stopped because the Universal engine was being removed in Dictation Settings."
        )
        : String(
          localized: "Live Preview stopped while the Universal engine is being removed.",
          comment:
            "History, a recording meeting: Live Preview stopped because the Universal engine is being removed in Dictation Settings."
        )
    case .stopped:
      return recordingEnded
        ? String(
          localized: "Live Preview stopped for \(name) before the recording ended.",
          comment:
            "History, a stopped meeting: one track's Live Preview stopped early; the placeholder is You or Call."
        )
        : String(
          localized: "Live Preview stopped for \(name). The recording continues.",
          comment:
            "History, a recording meeting: one track's Live Preview stopped; the placeholder is You or Call."
        )
    }
  }

  /// `m:ss`, or `h:mm:ss` from an hour. A clock that went backwards reads 0:00.
  static func elapsed(from start: Date, to now: Date) -> String {
    let seconds = max(0, Int(now.timeIntervalSince(start).rounded(.down)))
    let (h, m, s) = (seconds / 3_600, (seconds % 3_600) / 60, seconds % 60)
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
  }

  /// A playback position or length as `m:ss`, or `h:mm:ss` from an hour.
  static func clock(ms: Int) -> String {
    elapsed(
      from: Date(timeIntervalSince1970: 0), to: Date(timeIntervalSince1970: Double(ms) / 1_000))
  }

  /// The line under the meters about the call sound, or nil before a recording reports it.
  /// A capture that failed is never called a refusal: the recorder cannot tell the two apart.
  static func callSoundLine(_ status: MeetingTrackStatus?) -> String? {
    switch status {
    case .captured?:
      return String(
        localized: "Recording the call sound.",
        comment: "EnviousMeet, while recording: the sound the Mac plays is being recorded.")
    case .off?:
      return String(
        localized: "Only your microphone is recorded.",
        comment: "EnviousMeet, while recording: the call sound is switched off.")
    case .unsupported?:
      return unsupportedLine
    case .denied?, .failed?:
      return failedLine
    case nil:
      return nil
    }
  }

  /// #4248 G3/G4: the live card's line about the call's mute button. Nothing while the switch
  /// is off, no supported call is bound, or the call shows the user unmuted.
  static func muteLine(_ state: MeetingMuteFollower.State?, callApp: CallAppFamily?) -> String? {
    switch state {
    case .muted?:
      guard let callApp else {
        return String(
          localized: "You're muted in the call. Your voice is left out of the notes.",
          comment: "EnviousMeet, while recording: the call shows the user muted, app unknown.")
      }
      return String(
        localized: "You're muted in \(callApp.displayName). Your voice is left out of the notes.",
        comment:
          "EnviousMeet, while recording: the call app shows the user muted. The placeholder is the app's product name, for example Zoom or Google Meet."
      )
    case .checking?:
      return String(
        localized: "Checking your mute button. Your voice is being recorded.",
        comment: "EnviousMeet, while recording: the mute button has not been read yet.")
    case .cannotSee?:
      return String(
        localized: "EnviousMeet can't see your mute button, so your voice is being recorded.",
        comment: "EnviousMeet, while recording: the mute button can no longer be read.")
    case .unmuted?, .unbound?, .disabled?, nil:
      return nil
    }
  }

  /// Whether the recorder panel offers the call-sound settings fix next to its status line.
  static func offersCallSoundFix(_ status: MeetingTrackStatus?) -> Bool {
    status == .failed || status == .denied
  }

  static var unsupportedLine: String {
    String(
      localized: "Call sound needs macOS 14.2 or later. Only your microphone is recorded.",
      comment: "EnviousMeet: this Mac cannot record the sound it plays.")
  }

  static var failedLine: String {
    String(
      localized:
        "The call sound could not be recorded. Only your microphone is recorded. EnviousWispr needs to be allowed under Screen & System Audio Recording in System Settings.",
      comment:
        "EnviousMeet: recording the sound the Mac plays did not work. The last sentence names the macOS privacy setting."
    )
  }

  // MARK: - Processing

  /// `waitingOnSummary`: dictation is idle and a meeting summary call runs on this Mac, so a
  /// wait is for the summary (R50).
  static func stage(_ processing: MeetingCoordinator.Processing, waitingOnSummary: Bool = false)
    -> String
  {
    if processing.waitingForDictation, waitingOnSummary {
      return String(
        localized: "Paused while a meeting summary is written",
        comment: "EnviousMeet: the transcript waits until a summary on this Mac is finished.")
    }
    if processing.waitingForDictation {
      return String(
        localized: "Paused while you dictate",
        comment: "EnviousMeet: the transcript waits until the user's dictation is finished.")
    }
    switch processing.stage {
    case .transcribing?:
      return String(
        localized: "Writing the transcript",
        comment: "EnviousMeet: the meeting is being turned into words.")
    case .findingSpeakers?:
      return String(
        localized: "Finding the speakers",
        comment: "EnviousMeet: working out who said what.")
    case .composing?:
      return String(
        localized: "Putting it together",
        comment: "EnviousMeet: the last step, joining the words and the speakers.")
    case nil:
      return String(
        localized: "Getting ready",
        comment: "EnviousMeet: the transcript work is about to start.")
    }
  }

  /// The progress bar's fraction, or nil for an indeterminate bar.
  static func progress(_ processing: MeetingCoordinator.Processing) -> Double? {
    guard !processing.waitingForDictation,
      case .transcribing(_, let fraction)? = processing.stage, fraction.isFinite
    else { return nil }
    return min(1, max(0, fraction))
  }

  // MARK: - List

  enum Status: Equatable {
    case recording
    case saving
    case waiting
    case interrupted
    case transcribing
    case ready
    case needsAttention
    /// Nothing was recorded; the user's notes are kept (#3972 R53).
    case notesOnly
  }

  static func status(_ record: MeetingRecord, processingID: UUID?) -> Status {
    if processingID == record.id { return .transcribing }
    switch record.state {
    case .recording: return .recording
    case .stopping: return .saving
    case .interrupted: return .interrupted
    case .queued: return .waiting
    // No pass owns it (the first line above): its end could not be saved, and Transcribe
    // again recovers it (#4008).
    case .processing: return .needsAttention
    case .ready: return .ready
    case .failed: return .needsAttention
    case .notesOnly: return .notesOnly
    }
  }

  static func statusLabel(_ status: Status) -> String {
    switch status {
    case .recording:
      return String(localized: "Recording", comment: "EnviousMeet list: status of a meeting.")
    case .saving:
      return String(
        localized: "Saving", comment: "EnviousMeet list: the recording is being closed.")
    case .waiting:
      return String(
        localized: "Waiting",
        comment: "EnviousMeet list: the meeting waits for its turn to be transcribed.")
    case .interrupted:
      return String(
        localized: "Interrupted",
        comment:
          "EnviousMeet list: the recording was cut short (the app quit); what was recorded is kept and transcribed."
      )
    case .transcribing:
      return String(
        localized: "Transcribing", comment: "EnviousMeet list: status of a meeting.")
    case .ready:
      return String(localized: "Ready", comment: "EnviousMeet list: status of a meeting.")
    case .needsAttention:
      return String(
        localized: "Needs attention",
        comment: "EnviousMeet list: the transcript could not be made; the detail says why.")
    case .notesOnly:
      return String(
        localized: "Notes only",
        comment:
          "EnviousMeet list: nothing was recorded for this meeting, but the notes the user typed are kept."
      )
    }
  }

  /// The meeting's name: its title, else the date and time it started.
  static func title(_ record: MeetingRecord) -> String {
    if let title = record.title, !title.isEmpty { return title }
    let date = record.createdAt.formatted(date: .abbreviated, time: .shortened)
    if let app = record.callApp?.displayName {
      // #4012 D8: a detected call without a calendar or AI name says which app it was.
      return String(
        localized: "\(app) call, \(date)",
        comment:
          "EnviousMeet: a detected call's default name: the app's name (Zoom, Microsoft Teams) and the date and time it started."
      )
    }
    return String(
      localized: "Meeting, \(date)",
      comment: "EnviousMeet: a meeting's default name, from the date and time it started.")
  }

  static func duration(ms: Int) -> String {
    Duration.milliseconds(max(0, ms))
      .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
  }

  /// "2 speakers", or nil when the transcript has no speaker count yet.
  static func speakers(_ analysis: TranscriptSpeakerAnalysis?) -> String? {
    guard case .labeled(let count)? = analysis, count > 0 else { return nil }
    if count == 1 {
      return String(
        localized: "1 speaker", comment: "EnviousMeet list: the transcript found one person.")
    }
    return String(
      localized: "\(count) speakers",
      comment: "EnviousMeet list: how many people the transcript found (two or more).")
  }

  /// Why a meeting needs attention, from its failure code.
  static func failureLine(_ record: MeetingRecord) -> String? {
    if record.state == .notesOnly {
      return String(
        localized: "The recording failed. Your notes are kept.",
        comment: "EnviousMeet detail: nothing was recorded, but the notes the user typed are saved."
      )
    }
    guard record.state == .failed else { return nil }
    switch record.failureCode {
    case "no_audio"?, "audio_unreadable"?:
      return String(
        localized: "No audio could be read from this recording.",
        comment: "EnviousMeet detail: why a meeting has no transcript.")
    case "no_engine_downloaded"?:
      // #4578: neither speech engine was on the Mac when the transcript was due.
      return String(
        localized:
          "No speech engine was downloaded. Download one in Settings, then use Transcribe again.",
        comment:
          "EnviousMeet detail: why a meeting has no transcript: neither Parakeet nor Whisper is on this Mac."
      )
    case "audio_deleted"?:
      return String(
        localized: "The audio was deleted before it was transcribed.",
        comment: "EnviousMeet detail: why a meeting has no transcript.")
    default:
      return String(
        localized: "The transcript could not be made. Transcribe again to try once more.",
        comment: "EnviousMeet detail: why a meeting has no transcript, with what to do.")
    }
  }

  // MARK: - Actions

  /// Which meeting actions the detail offers now. Every action re-reads the meeting by its id
  /// before it runs; this only decides what is drawn enabled.
  struct Actions: Equatable {
    let transcribeAgain: Bool
    let deleteAudio: Bool
    let delete: Bool
  }

  /// `canTranscribeAgain` is the coordinator's answer (`MeetingCoordinator.canTranscribeAgain`,
  /// #4008), never re-derived here; the detail view also turns it off while one of its own
  /// actions is running (#4001 H12), so its missing-transcript hint can share the same answer.
  static func actions(_ record: MeetingRecord, isActive: Bool, canTranscribeAgain: Bool)
    -> Actions
  {
    Actions(
      transcribeAgain: canTranscribeAgain,
      // A notes-only meeting has no audio to delete, and never says it was deleted (R53).
      deleteAudio: record.audioKept && record.state != .notesOnly && !isActive
        && record.isWritableByThisBuild,
      delete: record.isWritableByThisBuild && !record.deletionRequested)
  }

  // MARK: - Notices

  /// Whether a notice offers Allow Microphone (the macOS prompt, or System Settings).
  static func offersMicrophoneFix(_ notice: MeetingCoordinator.Notice) -> Bool {
    notice == .microphoneDenied
  }

  /// #4601: whether a notice offers "How to fix" (the help section). Never the permission fix.
  static func offersMicrophoneHelp(_ notice: MeetingCoordinator.Notice) -> Bool {
    notice == .microphoneNotResponding
  }

  static func notice(_ notice: MeetingCoordinator.Notice) -> String {
    switch notice {
    case .microphoneDenied:
      return String(
        localized:
          "EnviousWispr needs microphone access to record a meeting. Allow it in System Settings, Privacy & Security, Microphone.",
        comment: "EnviousMeet: the microphone permission is missing.")
    case .microphoneUnavailable:
      return String(
        localized: "The microphone could not start. Check your microphone and try again.",
        comment: "EnviousMeet: the microphone did not start.")
    case .microphoneNotResponding:
      // #4601: one copy owner for dictation and meetings.
      return DictationNarrator.copy(for: .micNotResponding)
    case .finishDictationFirst:
      return String(
        localized: "Finish your dictation first, then start the meeting.",
        comment: "EnviousMeet: a dictation was still running when Start was pressed.")
    case .lowDisk:
      return String(
        localized: "Your Mac is almost out of space. Free up space to record a meeting.",
        comment: "EnviousMeet: not enough disk space to start.")
    case .stoppedLowDisk:
      return String(
        localized: "Recording stopped: your Mac is almost out of space.",
        comment: "EnviousMeet: the recording was ended because the disk is nearly full.")
    case .recordingStoppedFileError:
      return String(
        localized: "Recording stopped because a file could not be saved.",
        comment: "EnviousMeet: the recording was ended by a file error.")
    case .callSoundUnavailable:
      return unsupportedLine
    case .callSoundFailed:
      return failedLine
    case .storageFailed:
      return String(
        localized: "A change to a meeting could not be saved. Its last saved state is kept.",
        comment: "EnviousMeet: writing a meeting's details failed.")
    }
  }

  // MARK: - Menu bar

  /// What the menu bar's meeting block is built from (R34): the recorder is managed here and in
  /// History, never in a window of its own (F14).
  struct MenuFacts: Equatable {
    var phase: MeetingCoordinator.Phase
    var processing: MeetingCoordinator.Processing? = nil
    var callSound: MeetingTrackStatus? = nil
    /// The final pass waits for a meeting summary on this Mac, not for dictation (R50).
    var waitingOnSummary = false
  }

  /// One item of the meeting block. `.none` with `isEnabled` false is a status line.
  struct MenuItem: Equatable {
    enum Kind: Equatable { case control, elapsed, callSound, showLive, processing, showInHistory }
    enum Action: Equatable { case start, stop, show(UUID), none }
    let kind: Kind
    let title: String
    let action: Action
    let isEnabled: Bool
  }

  /// The block, in order: while recording, Open Live Meeting & Notes sits first above the status
  /// lines and Stop Meeting Recording sits below them; otherwise Start/Stop leads. A stopped
  /// meeting's after-recording pass follows.
  static func menuItems(_ facts: MenuFacts, now: Date) -> [MenuItem] {
    var items: [MenuItem] = []
    if case .recording(let meetingID, let startedAt) = facts.phase {
      items.append(
        MenuItem(
          kind: .showLive,
          title: String(
            localized: "Open Live Meeting & Notes",
            comment:
              "Menu bar menu: opens History on the meeting that is recording now, showing its live preview and notes."
          ),
          action: .show(meetingID), isEnabled: true))
      items.append(
        MenuItem(
          kind: .elapsed,
          title: String(
            localized: "Recording for \(elapsed(from: startedAt, to: now))",
            comment: "Menu bar menu: how long the meeting has been recording, e.g. 12:34."),
          action: .none, isEnabled: false))
      if let line = menuCallSoundLine(facts.callSound) {
        items.append(MenuItem(kind: .callSound, title: line, action: .none, isEnabled: false))
      }
      items.append(control(facts.phase))
    } else {
      items.append(control(facts.phase))
    }
    if let processing = facts.processing {
      items.append(
        MenuItem(
          kind: .processing,
          title: processingLine(processing, waitingOnSummary: facts.waitingOnSummary),
          action: .none, isEnabled: false))
      items.append(
        MenuItem(
          kind: .showInHistory,
          title: String(
            localized: "Show in History",
            comment: "Menu bar menu: opens History on the meeting whose transcript is being made."),
          action: .show(processing.meetingID), isEnabled: true))
    }
    return items
  }

  /// Whether the meeting block holds active work (starting, recording, stopping, or processing)
  /// and should sit at the top of the status menu rather than below Transcribe a File.
  static func shouldPromoteMenuItems(_ items: [MenuItem]) -> Bool {
    items.contains { $0.kind != .control || $0.action != .start }
  }

  /// Start or Stop, decided by the phase. A click decides again from the phase then.
  static func control(_ phase: MeetingCoordinator.Phase) -> MenuItem {
    switch phase {
    case .idle:
      return MenuItem(
        kind: .control,
        title: String(
          localized: "Start Meeting Recording",
          comment: "Menu bar menu: starts recording a meeting with EnviousMeet."),
        action: .start, isEnabled: true)
    case .starting:
      return MenuItem(
        kind: .control,
        title: String(
          localized: "Starting Meeting Recording",
          comment: "Menu bar menu: a meeting recording is starting (not clickable)."),
        action: .none, isEnabled: false)
    case .recording:
      return MenuItem(
        kind: .control,
        title: String(
          localized: "Stop Meeting Recording",
          comment: "Menu bar menu: stops the meeting recording."),
        action: .stop, isEnabled: true)
    case .stopping:
      return MenuItem(
        kind: .control,
        title: String(
          localized: "Saving Meeting Recording",
          comment: "Menu bar menu: the meeting recording is being saved (not clickable)."),
        action: .none, isEnabled: false)
    }
  }

  /// A short call-sound line for the menu; History shows the full sentence with its fix.
  static func menuCallSoundLine(_ status: MeetingTrackStatus?) -> String? {
    switch status {
    case .captured?:
      return String(
        localized: "Recording the call sound",
        comment: "Menu bar menu, while a meeting records: the sound the Mac plays is recorded.")
    case .off?:
      return String(
        localized: "Recording your microphone only",
        comment: "Menu bar menu, while a meeting records: the call sound is switched off.")
    case .unsupported?, .denied?, .failed?:
      return String(
        localized: "Call sound not recorded",
        comment: "Menu bar menu, while a meeting records: the call sound could not be recorded.")
    case nil:
      return nil
    }
  }

  /// The pass's stage, with its percent while the words are written.
  static func processingLine(_ processing: MeetingCoordinator.Processing, waitingOnSummary: Bool)
    -> String
  {
    let stage = stage(processing, waitingOnSummary: waitingOnSummary)
    guard let fraction = progress(processing) else { return stage }
    let percent = fraction.formatted(.percent.precision(.fractionLength(0)))
    return String(
      localized: "\(stage) (\(percent))",
      comment:
        "Menu bar menu: a stopped meeting's transcript work and how far it is, e.g. Writing the transcript (42%)."
    )
  }
}

/// What a meeting's Save writes (#3972 R38, Codex C10 r2): the visible transcript and the
/// user's notes, the notes read first so unknown notes are never written as no notes, and both
/// read again after that wait so a deletion or a new projection meanwhile wins.
@MainActor
enum MeetingExport {
  enum Outcome: Equatable {
    case document(String)
    case notesUnreadable
    /// The meeting is gone, deleting, or has nothing visible.
    case nothingToDeliver
  }

  static func document(
    meetingID: UUID, rowID: UUID, documents: MeetingDocumentsOwner,
    transcripts: TranscriptCoordinator, mode: FileImportCoordinator.DocumentView = .cleaned,
    timesOn: Bool = false
  ) async -> Outcome {
    guard await documents.load(meetingID) else {
      // A failed read is reported; a meeting deleted meanwhile simply delivers nothing.
      return documents.loadState(meetingID) == .failed ? .notesUnreadable : .nothingToDeliver
    }
    guard let live = transcripts.currentRow(id: rowID),
      let text = MeetingHistoryPresentation.deliveryText(
        live, projection: transcripts.meetingPresenter.meetingProjection(of: live),
        timesOn: timesOn, mode: mode)
    else { return .nothingToDeliver }
    let notes = documents.notes(meetingID).trimmingCharacters(in: .whitespacesAndNewlines)
    return .document(MeetingsPresentation.exportDocument(transcript: text, notes: notes))
  }

  /// The row whose words are delivered now: the committed row of a meeting EnviousMeet holds
  /// (nothing while it is being deleted), else the row of a meeting whose folder is gone.
  /// `orphanRow` is read only when no meeting record exists.
  static func deliveryRow(
    meetingID: UUID, meetings: MeetingCoordinator, transcripts: TranscriptCoordinator,
    orphanRow: () -> Transcript?
  ) -> Transcript? {
    if let record = meetings.record(id: meetingID) {
      guard !record.deletionRequested, record.committedTranscriptGeneration != nil else {
        return nil
      }
      return transcripts.verifiedRowForDelivery(id: record.transcriptID)
    }
    guard let orphanRow = orphanRow() else { return nil }
    return transcripts.verifiedRowForDelivery(id: orphanRow.id)
  }

  /// The visible words of the meeting's current delivery row. The row and its projection are
  /// resolved before `timesOn` and `mode` are read, so the caller's settings apply at that point.
  static func deliveryText(
    meetingID: UUID, meetings: MeetingCoordinator, transcripts: TranscriptCoordinator,
    orphanRow: () -> Transcript?, timesOn: () -> Bool,
    mode: () -> FileImportCoordinator.DocumentView
  ) -> String? {
    guard
      let row = deliveryRow(
        meetingID: meetingID, meetings: meetings, transcripts: transcripts, orphanRow: orphanRow)
    else { return nil }
    return MeetingHistoryPresentation.deliveryText(
      row, projection: transcripts.meetingPresenter.meetingProjection(of: row),
      timesOn: timesOn(), mode: mode())
  }

  /// What the page's Save as… writes, built after the panel closes from the row chosen before it.
  static func saveDocument(
    meetingID: UUID, rowID: UUID, documents: MeetingDocumentsOwner,
    transcripts: TranscriptCoordinator, mode: FileImportCoordinator.DocumentView, timesOn: Bool
  ) async -> HistoryDelivery.Document {
    switch await document(
      meetingID: meetingID, rowID: rowID, documents: documents,
      transcripts: transcripts, mode: mode, timesOn: timesOn)
    {
    case .document(let document):
      return .text(document)
    case .notesUnreadable:
      return .refused(
        String(
          localized: "Your notes could not be read, so nothing was saved. Try again.",
          comment:
            "History, a meeting: Save stopped because the meeting's notes file could not be read."
        ))
    case .nothingToDeliver:
      return .nothing
    }
  }

  /// Lightweight subtitle eligibility computed strictly against the `.visible` (`showEcho: false`)
  /// projection so hidden echo lines and unavailable/deleted meetings never leak (#5044).
  static func subtitleCapabilities(
    _ row: Transcript, transcripts: TranscriptCoordinator, sidecar: TranscriptTimingSidecar?
  ) -> SubtitleCapabilities {
    guard let visibleTurnIDs = transcripts.meetingPresenter.visibleSubtitleTurnIDs(of: row) else {
      return .unavailable
    }
    return SubtitleExporter.meetingCapabilities(
      row, visibleTurnIDs: visibleTurnIDs, sidecar: sidecar)
  }

  /// Resolves visible turn IDs for subtitle export when the meeting is still deliverable
  /// and carries a `.visible` (`showEcho: false`) projection.
  static func visibleSubtitleTurnIDs(
    for row: Transcript, meetingID: UUID, meetings: MeetingCoordinator,
    transcripts: TranscriptCoordinator
  ) -> Set<String>? {
    guard !meetings.isDeletionRequested(for: meetingID),
      let record = meetings.record(id: meetingID),
      !record.deletionRequested, !meetings.isActive(meetingID),
      record.transcriptID == row.id, record.committedTranscriptGeneration != nil
    else { return nil }
    return transcripts.meetingPresenter.visibleSubtitleTurnIDs(of: row)
  }
}
