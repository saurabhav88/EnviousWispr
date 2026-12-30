import Foundation

/// Where a meeting was started from (telemetry `entry_point`): History's Meetings header or
/// the menu bar (#3972 R34). Rows sent by earlier development builds may say `page` (the
/// EnviousMeet page started meetings before it became settings only); that value is history,
/// never a Start this build makes.
public enum MeetingEntryPoint: String, Sendable, Equatable {
  case history
  case menu
  /// Started for a call EnviousMeet noticed (#4012): the user's Yes, or Start by itself.
  case detected
  /// Started with the user's global Start/Stop meeting shortcut (#5746, ENVIOUSWISPR-88).
  case hotkey
}

/// #4248: what following the call's mute button did in one recording, frozen at capture stop.
/// Applied behavior only, never whether anything private stayed out.
public struct MuteFollowSummary: Sendable, Equatable {
  /// "Leave my voice out when I'm muted" at stop.
  public let enabledAtStop: Bool
  /// Time a supported call was bound while the switch was on: the denominator of both shares.
  public let eligibleSeconds: Double
  /// Eligible time spent checking or unable to read the mute button.
  public let unknownSeconds: Double
  /// Microphone audio written as silence.
  public let silencedSeconds: Double
  /// Mute readings decided.
  public let reads: Int

  public init(
    enabledAtStop: Bool, eligibleSeconds: Double, unknownSeconds: Double,
    silencedSeconds: Double, reads: Int
  ) {
    self.enabledAtStop = enabledAtStop
    self.eligibleSeconds = eligibleSeconds
    self.unknownSeconds = unknownSeconds
    self.silencedSeconds = silencedSeconds
    self.reads = reads
  }

  /// A share of eligible time, nil when nothing was eligible; clamped to 0...1.
  func share(_ seconds: Double) -> Double? {
    guard eligibleSeconds > 0, eligibleSeconds.isFinite, seconds.isFinite else { return nil }
    return min(1, max(0, seconds / eligibleSeconds))
  }
  public var silencedShare: Double? { share(silencedSeconds) }
  public var unknownShare: Double? { share(unknownSeconds) }
}

/// The one `meeting.ended` row (#3972 R11, plan C4): one row per meeting attempt, at its
/// terminal. Shape only: never words, names, titles, paths or ids. Built by `MeetingCoordinator`,
/// sent by `TelemetryService.trackMeetingEnded`.
///
/// An attempt is one Start, or one Retry. A recording interrupted by a quit or crash is still
/// the same attempt after the relaunch; facts frozen in memory at its start (`entryPoint`,
/// `diskStopped`) are then unknown and travel as nil, never guessed.
public struct MeetingEndedTelemetry: Equatable, Sendable {
  public enum Outcome: String, Sendable, CaseIterable {
    case ready
    case readyWithGaps = "ready_with_gaps"
    case failed
    case startFailed = "start_failed"
    case interruptedReady = "interrupted_ready"
    case deletedBeforeReady = "deleted_before_ready"
  }

  public let outcome: Outcome
  /// Nil when not known (an attempt recovered after a relaunch).
  public let entryPoint: MeetingEntryPoint?
  public let durationSeconds: Double
  public let microphoneTrack: MeetingTrackStatus
  public let callSoundTrack: MeetingTrackStatus
  /// #3973 C3: the engine the attempt resolved to (Parakeet when Whisper fell back); nil when
  /// it never resolved (a Start that failed, a meeting deleted before its pass began).
  public let engine: MeetingEngineChoice?
  public let speakerCount: Int
  public let processingSeconds: Double
  public let audioSeconds: Double
  public let yieldCount: Int
  /// Failed pieces plus damaged-audio markers in the transcript.
  public let gapCount: Int
  /// #5414: pieces whose decode the engine cut short or stopped for repetition (their kept text is
  /// in the transcript). Nil when no pass finished.
  public let stoppedEarlyPieces: Int?
  public let echoHiddenCount: Int
  /// The recording was ended by the low-disk floor. Nil when not known.
  public let diskStopped: Bool?
  /// What was decided about a summary at this terminal (#3972 R48, R54).
  public let summaryPlan: SummaryPlan
  /// Whether the meeting had notes at this terminal; false when it has no folder (R54).
  public let hasNotes: Bool
  /// #4121: the call-sound capture's starting output transport class and configured rate, its
  /// completed rebuilds and the change rows past the cap, from the recorder's summary frozen at
  /// stop. All nil when the attempt has no summary (the call sound never started, or an attempt
  /// recovered after a relaunch); a known zero count stays 0. They describe this attempt's
  /// recording (a Retry inherits them), never a count of distinct capture starts.
  public let callOutputTransport: String?
  public let callCaptureRateHz: Int?
  public let callRebuilds: Int?
  public let callReportsOmitted: Int?
  /// #4013: what automatic speaker naming achieved, from the summary of the reconciled row the
  /// durable History write stored. Each is nil when not known, and all are nil when the
  /// attempt has no committed summary; a known zero count stays 0.
  public let speakerNamesSurface: SpeakerNamingSummary.Surface?
  public let speakerNamesOutcome: SpeakerNamingSummary.Outcome?
  public let autoNamedCount: Int?
  /// #4013 reading resilience §3.4: the committed summary's read health; nil without a committed
  /// summary or without capture attempts.
  public let speakerReadHealth: SpeakerReadHealth?
  /// #4248: the recording's mute following, frozen at capture stop; nil when the attempt has no
  /// summary (a Start that failed, an attempt recovered after a relaunch). A Retry inherits it.
  public let muteFollow: MuteFollowSummary?
  /// #4249: how the recording ended and how it related to a call, frozen at its stop. Nil when
  /// not known (an attempt recovered after a relaunch, a Start that never recorded).
  public let provenance: Provenance?
  /// #4355 PR B: what echo cleanup did in the recording, frozen at its stop; nil when not known
  /// (a Start that failed, an attempt recovered after a relaunch). A Retry inherits it.
  public let echo: MeetingEchoSummary?
  /// #4355 PR C: what live speaker labels did in the recording, frozen at its stop; nil when not
  /// known (no live speaker owner, a Start that failed, an attempt recovered after a relaunch).
  public let liveSpeakers: MeetingLiveSpeakerSummary?
  /// #5466 (`caller_read`): whether a calling site's in-call panel named the other party during
  /// the recording. Nil when no capture of such a page qualified, and on every later attempt.
  /// A yes or no only: never the name or number.
  public let callerRead: Bool?

  /// #4249: why the recording stopped (closed values, diagnostic only).
  public enum StopReason: String, Sendable, CaseIterable, Equatable {
    /// Stop from the menu bar, History, the meeting page or deletion.
    case user
    /// The call-end countdown ran out.
    case callCountdown = "call_countdown"
    /// End recording on the call-end countdown.
    case callEndButton = "call_end_button"
    /// Stop recording on "Did your call end?".
    case callEndConfirmed = "call_end_confirmed"
    /// Yes to a new call: the old recording stopped for the switch.
    case callSwitch = "call_switch"
    /// "Still in a meeting?" ran out.
    case silenceTimeout = "silence_timeout"
    /// End recording on "Still in a meeting?".
    case silenceEndButton = "silence_end_button"
    /// The low-disk floor.
    case disk
    /// App quit.
    case quit
    /// The microphone failed, or a detected Start was withdrawn after capture began.
    case failed
  }

  /// #4249: how the recording was linked to a call.
  public enum CallLink: String, Sendable, CaseIterable, Equatable {
    /// Yes on the call prompt (or on a switch question).
    case prompt
    /// Started by itself for a detected call.
    case auto
    /// A menu or History start linked to the live call.
    case manual
    /// A hand start that a call existed for but was not linked.
    case unlinked
    /// A hand start with no call.
    case noCall = "no_call"
  }

  /// #4249: what started a call-end countdown.
  public enum EndTrigger: String, Sendable, CaseIterable, Equatable {
    case micRelease = "mic_release"
    case window
  }

  /// #4249: the recording's stop provenance; each part nil when not known.
  public struct Provenance: Equatable, Sendable {
    public var stopReason: StopReason?
    public var callLink: CallLink?
    /// The last countdown's trigger; nil when no countdown started.
    public var endTrigger: EndTrigger?
    /// Keep recording presses on the countdown, "Did your call end?" and "Still in a meeting?".
    public var keepCount: Int?

    public init(
      stopReason: StopReason? = nil, callLink: CallLink? = nil, endTrigger: EndTrigger? = nil,
      keepCount: Int? = nil
    ) {
      self.stopReason = stopReason
      self.callLink = callLink
      self.endTrigger = endTrigger
      self.keepCount = keepCount
    }
  }

  /// The summary decision taken when the meeting ends (R48, R54).
  public enum SummaryPlan: String, Sendable, CaseIterable {
    /// A summary will be written.
    case scheduled
    /// "Write a summary when a meeting ends" is off.
    case off
    /// No AI Polish provider is selected.
    case noProvider = "no_provider"
    /// The selected provider or model cannot write summaries.
    case unsupported
    /// The meeting did not become ready (failed, start failed, deleted, notes only), or a
    /// Transcribe again replaced its transcript (#3973 C2: a replacement never writes a summary
    /// by itself; the existing one shows as out of date until Write again).
    case notApplicable = "not_applicable"
  }

  public init(
    outcome: Outcome, entryPoint: MeetingEntryPoint?, durationSeconds: Double,
    microphoneTrack: MeetingTrackStatus, callSoundTrack: MeetingTrackStatus,
    engine: MeetingEngineChoice?, speakerCount: Int, processingSeconds: Double,
    audioSeconds: Double, yieldCount: Int, gapCount: Int, echoHiddenCount: Int, diskStopped: Bool?,
    summaryPlan: SummaryPlan, hasNotes: Bool, callSound: CallSoundSummary? = nil,
    speakerNaming: SpeakerNamingSummary? = nil, muteFollow: MuteFollowSummary? = nil,
    provenance: Provenance? = nil, echo: MeetingEchoSummary? = nil,
    liveSpeakers: MeetingLiveSpeakerSummary? = nil, stoppedEarlyPieces: Int? = nil,
    callerRead: Bool? = nil
  ) {
    self.outcome = outcome
    self.entryPoint = entryPoint
    self.durationSeconds = durationSeconds
    self.microphoneTrack = microphoneTrack
    self.callSoundTrack = callSoundTrack
    self.engine = engine
    self.speakerCount = speakerCount
    self.processingSeconds = processingSeconds
    self.audioSeconds = audioSeconds
    self.yieldCount = yieldCount
    self.gapCount = gapCount
    self.stoppedEarlyPieces = stoppedEarlyPieces
    self.echoHiddenCount = echoHiddenCount
    self.diskStopped = diskStopped
    self.summaryPlan = summaryPlan
    self.hasNotes = hasNotes
    self.callOutputTransport = callSound?.outputTransport
    self.callCaptureRateHz = callSound?.configuredRateHz
    self.callRebuilds = callSound?.rebuilds
    self.callReportsOmitted = callSound?.omittedReports
    self.speakerNamesSurface = speakerNaming?.surface
    self.speakerNamesOutcome = speakerNaming?.outcome
    self.autoNamedCount = speakerNaming?.autoNamedCount
    self.speakerReadHealth = speakerNaming?.readHealth
    self.muteFollow = muteFollow
    self.provenance = provenance
    self.echo = echo
    self.liveSpeakers = liveSpeakers
    self.callerRead = callerRead
  }

  /// Processing seconds per audio second; 0 when there was no audio or either value is not a
  /// finite number (a start failure, an empty meeting), so the property is always finite.
  public var realTimeFactor: Double {
    guard audioSeconds > 0, audioSeconds.isFinite, processingSeconds.isFinite else { return 0 }
    let value = processingSeconds / audioSeconds
    return value.isFinite ? value : 0
  }

  /// A Start refused before any meeting existed, or a start that recorded nothing.
  public static func startFailed(
    entryPoint: MeetingEntryPoint, microphone: MeetingTrackStatus, callSound: MeetingTrackStatus
  ) -> MeetingEndedTelemetry {
    MeetingEndedTelemetry(
      outcome: .startFailed, entryPoint: entryPoint, durationSeconds: 0,
      microphoneTrack: microphone,
      callSoundTrack: callSound, engine: nil, speakerCount: 0, processingSeconds: 0,
      audioSeconds: 0,
      yieldCount: 0, gapCount: 0, echoHiddenCount: 0, diskStopped: false,
      summaryPlan: .notApplicable, hasNotes: false)
  }
}

/// The one `meeting.summary_finished` row (#3972 R48, R54, R57; #4443): exactly one per summary
/// attempt, when it ends. Shape only: the outcome, where the model ran, the closed provider enum,
/// optional fallback mode (`highlights`), and (when `outcome == .failed` or `fallback != nil`) the
/// failure reason; never text, names, model names or ids.
/// Built by `MeetingSummaryOwner`, sent by `TelemetryService.trackMeetingSummaryFinished`.
public struct MeetingSummaryFinishedTelemetry: Equatable, Sendable {
  public enum Outcome: String, Sendable, CaseIterable {
    /// The summary was saved.
    case written
    /// The provider or model cannot write summaries (including a window too small, an Ollama
    /// app too old, or a meeting too long for the model).
    case unsupported
    /// No AI Polish provider is selected.
    case noProvider = "no_provider"
    /// The provider failed, timed out, cut its answer or answered with nothing.
    case failed
    /// The meeting was deleted, the app quit, or the attempt was replaced.
    case cancelled
    /// The answer was not saved because the meeting changed meanwhile, or the summary is the
    /// user's own text.
    case stale
    /// Known inputs had no visible transcript text; no summary model call was made (#4148).
    case nothingToSummarize = "nothing_to_summarize"
  }

  public enum ProviderKind: String, Sendable, CaseIterable {
    case local
    case hosted
    /// Exactly when `outcome` is `noProvider` (R57).
    case none
  }

  /// Closed fallback path taken when model generation failed (#4443, #5049).
  public enum Fallback: String, Sendable, CaseIterable {
    case highlights
  }

  /// Closed failure class when `outcome == .failed` or `fallback != nil` (#4443).
  public enum FailureReason: String, Sendable, CaseIterable {
    case truncated
    case tooLong = "too_long"
    case empty
    case timedOut = "timed_out"
    case providerFailed = "provider_failed"
    case cloudModelUnavailable = "cloud_model_unavailable"
    case notesUnreadable = "notes_unreadable"
    case storageFailed = "storage_failed"
    case windowTooSmall = "window_too_small"
  }

  public let outcome: Outcome
  public let providerKind: ProviderKind
  public let provider: LLMProvider
  public let fallback: Fallback?
  public let failureReason: FailureReason?

  public init(
    outcome: Outcome,
    providerKind: ProviderKind,
    provider: LLMProvider,
    fallback: Fallback? = nil,
    failureReason: FailureReason? = nil
  ) {
    self.outcome = outcome
    self.providerKind = outcome == .noProvider ? .none : providerKind
    self.provider = outcome == .noProvider ? .none : provider
    let allowsFallback =
      outcome != .noProvider && outcome != .unsupported && outcome != .nothingToSummarize
    let resolvedFallback = allowsFallback ? fallback : nil
    self.fallback = resolvedFallback
    self.failureReason = (outcome == .failed || resolvedFallback != nil) ? failureReason : nil
  }
}
