import Foundation

public enum AppConstants {
  public static let appName =
    Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "EnviousWispr"
  public static let appVersion: String = {
    let raw =
      Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    // Strip leading "v" and git metadata (e.g. "v1.0.6-1-gabcdef-dev" → "1.0.6")
    let stripped = raw.hasPrefix("v") ? String(raw.dropFirst()) : raw
    return stripped.split(separator: "-").first.map(String.init) ?? stripped
  }()
  public static let appSupportDir = "EnviousWispr"
  public static let transcriptsDir = "transcripts"
  /// Siblings of `transcriptsDir` that Delete All moves the folder through (#4001 H7), each
  /// followed by a UUID. A handoff folder holds rows not yet cleared for removal (a Delete All
  /// that failed or was interrupted part way); the next start clears it for removal and removes
  /// it (#4075 G1). A deleting folder is removed in the background, and again by the next start
  /// if that was interrupted.
  public static let transcriptsHandoffPrefix = ".transcripts-handoff-"
  public static let transcriptsDeletingPrefix = ".transcripts-deleting-"
  /// Sibling lock file cooperating app copies take around Delete All's renames and start-up's
  /// finishing of a handoff folder (#4075 G1).
  public static let transcriptsDeleteAllLockName = ".transcripts-delete-all.lock"
  /// EnviousMeet recordings (#3972): one folder per meeting holding `meeting.json` and the
  /// track segment files. Never scanned by crash recovery, which reads `audio_recovery/` only.
  public static let meetingsDir = "Meetings"
  /// Child of `transcriptsDir` holding Escape Recovery rows that are not yet
  /// permanent (#2087). Deliberately a SUBDIRECTORY: `TranscriptStore.loadAll()`
  /// is non-recursive and filters on a `.json` path extension, so a pending row
  /// is invisible to it — and to any older build — without needing a flag those
  /// readers would have to remember to check. Location is the class; the
  /// `escapeRecoveredAt` field is only the value.
  public static let pendingTranscriptsDir = "pending"
  /// Hidden child of `transcriptsDir` holding subtitle timing sidecars (`<rowID>.json`)
  /// (#5044). Nested here so `TranscriptStore.deleteAll()` covers it in one atomic folder
  /// handoff; ignored recursively by `HistoryCatalogSources` and ignored by
  /// `TranscriptStore`'s non-recursive `.json` discovery.
  public static let transcriptTimingsDir = ".timings"
  /// Hidden child of `transcriptsDir` holding durable pending-timing recovery journals and staged
  /// pending-timing deletion files (#5044). Kept separate from `transcriptTimingsDir` so `.timings`
  /// permission/ENOTDIR failures do not block journaling, and kept off `transcripts/` root so
  /// launch recovery never lists every transcript row.
  public static let transcriptTimingRecoveryDir = ".timing-recovery"
  /// Hidden child of `transcriptsDir` temporarily staging timed transcript rows during atomic
  /// deletion (`TranscriptStore.Operations.remove(id:)`) so startup recovery can finish or restore
  /// interrupted deletes (#5044).
  public static let transcriptRowDeletionStagingDir = ".deleting-rows"
  /// How long an un-kept Escape Recovery row remains restorable (#2087, founder
  /// 2026-08-16). Read-time evaluation against this window is authoritative;
  /// on-disk cleanup is hygiene that cannot run while the app is not running,
  /// so user-facing copy must say "removed within 24 hours", never "destroyed
  /// at the deadline".
  public static let pendingTranscriptRetention: TimeInterval = 24 * 60 * 60
  /// Tolerated forward clock skew before a pending stamp is treated as corrupt
  /// rather than fresh (#2087).
  public static let pendingClockSkewTolerance: TimeInterval = 60
  /// The Setup window's title, translated. Never compared: the window is found by
  /// `onboardingWindowID` (#3142).
  public static var onboardingWindowTitle: String {
    String(localized: "Setup", comment: "Title of the first-run setup window.")
  }
  /// The onboarding scene's id. SwiftUI sets it as the window's `identifier` (measured
  /// 2026-09-25, `Window(_:id:)` on macOS 27), so the window is found by it, never by its
  /// title, which becomes translatable (#3142).
  public static let onboardingWindowID = "onboarding"

  /// The directory EnviousWispr writes into. Sole owner: `StorageRoot`.
  ///
  /// **Deliberately still the STANDARD path, not `StorageRoot.live` (#2695).**
  /// Switching the stores to a resolved root before the verified data handoff
  /// exists would take an existing user's dictation history and recoverable
  /// recordings out of the app the moment their data directory turned
  /// read-only: the files stay on disk, the app reads only the new root, and
  /// repairing the machine does not bring them back because the new root stays
  /// authoritative by design. Reproduced by Codex against the real resolver.
  /// The switch lands with the handoff.
  ///
  /// **The previous temporary-directory fallback is deleted, and its deletion
  /// is the point.** It handled an ABSENT lookup result only, so it could not
  /// fire for the case that actually reaches users — a lookup that returns the
  /// standard path while that path is unwritable (#2690) — and its destination
  /// was purgeable by the system, so a user whose dictation history landed
  /// there lost it with nothing reporting the loss. A fallback that cannot fire
  /// when it is needed and loses data when it does is worse than none.
  public static var appSupportURL: URL { StorageRoot.standardDirectory }
}

// MARK: - Speech Segment

/// A contiguous range of audio samples identified as speech by VAD.
public struct SpeechSegment: Sendable, Codable {
  public let startSample: Int
  public let endSample: Int
  public init(startSample: Int, endSample: Int) {
    self.startSample = startSample
    self.endSample = endSample
  }
}

// MARK: - Capture Result

/// Capture-health facts for one recording, assembled by the ACTIVE SOURCE at
/// stop time (#1434). One object for both the in-process and XPC stop paths —
/// the XPC stop reply encodes/decodes exactly this struct; telemetry
/// properties (`capture_native_rate_hz`, the counters) are DERIVED from it,
/// never plumbed as separate side channels.
public struct CaptureStopMetadata: Sendable, Codable, Equatable {
  /// The native rate the capture's converter ran at — the prepare-time read of
  /// whichever prepare produced this capture (post-rebuild when the format
  /// stabilization check forced a rebuild). Nil when the source doesn't track
  /// a native rate.
  public let nativeRateHz: Double?
  /// Chunks the RT ring refused because the consumer lagged (drop = lost audio).
  public let ringDropCount: Int
  /// AVAudioConverter calls that returned an error (converted chunk lost). A SUBSET
  /// of `lostChunkCount`, never an independent addend in `inputTimelineGapCount` —
  /// every converter failure also returns `.lost`, so summing both counts the same
  /// chunk twice (r8).
  public let converterErrorCount: Int
  /// Converter calls that produced zero output frames (expected once at
  /// priming; more than ~1 per session is a signal). Deliberately NOT part of
  /// `inputTimelineGapCount`: a priming call CONSUMES its input and emits it on
  /// the following call, so the output timeline stays continuous.
  public let zeroOutputCount: Int
  /// `AudioUnitRender` calls that returned a non-`noErr` status (that whole
  /// callback's frames never reached the ring = lost audio).
  public let renderFailureCount: Int
  /// Render callbacks whose hardware slice exceeded the scratch allocation, so
  /// the excess frames of that callback were clamped away = lost audio.
  ///
  /// This and `renderFailureCount` are dev-log + `inputTimelineGapCount` only.
  /// The three older counters also travel to `dictation.completed`; these two
  /// deliberately do NOT yet, because that chain spans four layers and a PostHog
  /// property-naming decision that is a separate change, not a deferred half of
  /// this one. The asymmetry is recorded so it reads as chosen, not forgotten,
  /// and tracked in #1847.
  public let oversizedSliceCount: Int
  /// Gaps that accrued while the warm unit was PRE-ROLLING, before this session's
  /// counters were reset (#1788 cloud review r4). The other counters are reset per
  /// session on purpose, so idle-time faults cannot bleed into a recording's
  /// #1434 telemetry — but the wake measurement spans retained pre-roll, so for
  /// IT those gaps are inside the window and erasing them would let the line
  /// claim `exact` over a stream that provably lost frames. Carried separately
  /// rather than folded into the four counters above, which must keep meaning
  /// "this session". Deliberately CONSERVATIVE: it spans the whole idle stretch
  /// rather than only the ~500ms the ring still holds, so it can say `floor` when
  /// `exact` was defensible. A measurement authority fails closed.
  public let preRollGapCount: Int
  /// Popped chunks that died between the ring and `PreRollForwarder.route` for any
  /// reason other than a benign converter priming call — buffer allocation failure
  /// under memory pressure, an unreadable converted buffer, or any future early
  /// exit. A CATCH-ALL by design: #1788 rounds 3, 5 and 7 each uncovered another
  /// silent `return false` on that path, so the count now lives at the single point
  /// a chunk can die rather than at each reason it might, and a new exit has to
  /// declare itself through `ForwardOutcome`.
  public let lostChunkCount: Int
  /// A stream-format / nominal-rate change notification fired for the bound
  /// device while capturing (#1434 — log-and-telemetry only in v1; never
  /// interrupts the recording).
  public let rateDivergenceDetected: Bool
  /// The bound device's total native input channel count, summed across every
  /// input stream at prepare time (#1523 — fleet-visibility for the multi-channel
  /// down-mix. AUHAL always takes channel 0; this records how many channels the
  /// device exposed so a >1-channel population is measurable). Nil when the
  /// source doesn't read a channel count (e.g. proxy-origin stalls).
  public let nativeChannelCount: Int?
  /// #2664: the device input channel (0-based) the mono capture ACTUALLY took.
  /// 0 is the default channel (no channel map set, today's behaviour for every
  /// device); a positive value means the user's per-device socket choice was
  /// applied. Nil means "not measured" (a source that binds no HAL unit), never
  /// 0 — the same absent-vs-zero rule `nativeChannelCount` follows.
  public let inputChannel: Int?

  /// Every way the captured stream can lose frames between the microphone and
  /// the pipeline, summed. THE point of this property is to be the one place
  /// that enumerates them, so anything measuring positions in the sample stream
  /// asks one question instead of rediscovering the edges one review round at a
  /// time (#1788 took three rounds of exactly that). Zero means the sample
  /// stream is a faithful, gap-free timeline of what the device delivered, so a
  /// sample INDEX is an exact elapsed time; nonzero makes any such index a lower
  /// bound. The four edges, all in `HALDeviceInputSource`:
  /// ONE ADDEND PER DEATH POINT, which is what keeps this sum honest:
  ///   1. `AudioUnitRender` returned an error   -> `renderFailureCount`
  ///   2. slice larger than the scratch buffer  -> `oversizedSliceCount`
  ///   3. RT ring full, consumer lagging        -> `ringDropCount`
  ///   4. ANY death on the pop->route path      -> `lostChunkCount`
  /// 1-3 are separate because each is a distinct death point in the RT callback,
  /// before a chunk ever reaches the consumer. 4 is a single catch-all because that
  /// path kept sprouting new silent exits (r3, r5, r7 each found one), so
  /// `ForwardOutcome` now forces every exit to declare loss and this counts them all.
  ///
  /// `converterErrorCount` is deliberately NOT an addend: every converter failure
  /// also returns `.lost`, so it is a SUBSET of `lostChunkCount` kept for #1434
  /// diagnostic breakdown. Adding both double-counted the same lost chunk (r8 —
  /// introduced by r7's own fix, which is the hazard of a catch-all landing beside
  /// per-cause counters). A zero-frame converter output is not a gap at all (see
  /// `zeroOutputCount`). Before adding an addend here, ask whether its chunk already
  /// dies at an existing death point.
  ///
  /// The WINDOW matters as much as the edge list: a measured wake starts inside
  /// retained pre-roll, so `preRollGapCount` is part of the sum even though the
  /// four session counters are reset before that pre-roll is drained. Counting
  /// the right edges over the wrong window was cloud review r4 on #1788, after
  /// r1-r3 each found a different edge — the same root cause four times, which
  /// is why both halves are stated here rather than in a call site.
  public var inputTimelineGapCount: Int {
    renderFailureCount + oversizedSliceCount + ringDropCount + lostChunkCount
      + preRollGapCount
  }

  public init(
    nativeRateHz: Double?,
    ringDropCount: Int = 0,
    converterErrorCount: Int = 0,
    zeroOutputCount: Int = 0,
    renderFailureCount: Int = 0,
    oversizedSliceCount: Int = 0,
    preRollGapCount: Int = 0,
    lostChunkCount: Int = 0,
    rateDivergenceDetected: Bool = false,
    nativeChannelCount: Int? = nil,
    inputChannel: Int? = nil
  ) {
    self.nativeRateHz = nativeRateHz
    self.ringDropCount = ringDropCount
    self.converterErrorCount = converterErrorCount
    self.zeroOutputCount = zeroOutputCount
    self.renderFailureCount = renderFailureCount
    self.oversizedSliceCount = oversizedSliceCount
    self.preRollGapCount = preRollGapCount
    self.lostChunkCount = lostChunkCount
    self.rateDivergenceDetected = rateDivergenceDetected
    self.nativeChannelCount = nativeChannelCount
    self.inputChannel = inputChannel
  }

  /// Counters decode as ABSENT-MEANS-ZERO rather than as required keys, so a stop
  /// reply produced before a given counter existed still decodes. The synthesized
  /// decoder would instead throw on the missing key, which is how #1788's two new
  /// gap counters would have broken the #1523 forward-compatibility test. Adding
  /// another counter therefore needs a line here as well as in
  /// `inputTimelineGapCount` — both are deliberate, both fail loudly in tests.
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    nativeRateHz = try c.decodeIfPresent(Double.self, forKey: .nativeRateHz)
    ringDropCount = try c.decodeIfPresent(Int.self, forKey: .ringDropCount) ?? 0
    converterErrorCount = try c.decodeIfPresent(Int.self, forKey: .converterErrorCount) ?? 0
    zeroOutputCount = try c.decodeIfPresent(Int.self, forKey: .zeroOutputCount) ?? 0
    renderFailureCount = try c.decodeIfPresent(Int.self, forKey: .renderFailureCount) ?? 0
    oversizedSliceCount = try c.decodeIfPresent(Int.self, forKey: .oversizedSliceCount) ?? 0
    preRollGapCount = try c.decodeIfPresent(Int.self, forKey: .preRollGapCount) ?? 0
    lostChunkCount = try c.decodeIfPresent(Int.self, forKey: .lostChunkCount) ?? 0
    rateDivergenceDetected =
      try c.decodeIfPresent(Bool.self, forKey: .rateDivergenceDetected) ?? false
    nativeChannelCount = try c.decodeIfPresent(Int.self, forKey: .nativeChannelCount)
    inputChannel = try c.decodeIfPresent(Int.self, forKey: .inputChannel)
  }
}

/// Atomic result from stopCapture(): audio samples + VAD speech segments.
/// Bundling these together eliminates the ordering dependency between
/// stopCapture() and getVADSegments() across the XPC boundary.
public struct CaptureResult: Sendable {
  public let samples: [Float]
  public let vadSegments: [SpeechSegment]
  /// Capture-health metadata from the active source (#1434); nil on legacy /
  /// unpopulated paths.
  public let metadata: CaptureStopMetadata?
  public init(
    samples: [Float], vadSegments: [SpeechSegment] = [],
    metadata: CaptureStopMetadata? = nil
  ) {
    self.samples = samples
    self.vadSegments = vadSegments
    self.metadata = metadata
  }
}

// MARK: - Audio Constants

public enum AudioConstants {
  /// Target sample rate for ASR processing (16kHz mono).
  public static let sampleRate: Double = 16000.0

  /// Audio channels for recording (mono).
  public static let channels: Int = 1

  /// Audio buffer size for capture tap (256ms at 16kHz).
  public static let captureBufferSize: Int = 4096

  /// Minimum samples required for valid transcription (1 second).
  public static let minimumTranscriptionSamples: Int = 16000

  /// Audio kept on each side of a detected speech range before recognition (100 ms): dictation's
  /// trim (`SampleFilter`) and meeting Whisper's speech-only decode (#4254) both use it. It is
  /// the padding measured to restore a soft spoken start that the detector's boundary trimmed
  /// (#604), separate from the VAD's own segmentation padding (zero).
  public static let speechPaddingSamples: Int = 1600

  /// #4841: silent-mic notice thresholds, in live samples at `sampleRate` (16 kHz).
  /// Founder decision 2026-11-22, matching the industry leader: a calm notice
  /// after 5 s of exact zeros mid-take or 6 s when silent since the take started,
  /// and a stronger notice at 15 s in either case. Exact zeros never end a take;
  /// these only choose which notice the pill shows.
  public static let silentMicCalmMidTakeSamples: Int = Int(5.0 * sampleRate)
  public static let silentMicCalmSinceStartSamples: Int = Int(6.0 * sampleRate)
  public static let silentMicStrongSamples: Int = Int(15.0 * sampleRate)

}

// MARK: - Crash-Recovery Constants

/// Tuning + format constants for the crash-recovery audio spool (#1063). A
/// recording is streamed to an encrypted, append-only `.ewrec` file while
/// recording so a crash / OS memory-kill / kernel panic / power loss mid-take
/// is recoverable on the next launch. Proposed flush/watermark values; tuned
/// with empirical evidence in PR1/PR3.
public enum RecoveryConstants {
  /// Subdirectory of Application Support holding spool files.
  public static let spoolDirectoryName = "audio_recovery"
  /// File extension for a spool file (named `<recoverySessionID>.ewrec`).
  public static let fileExtension = "ewrec"
  /// File extension for a per-spool recovery-ATTEMPT marker (#1063 PR2). Written
  /// durably (fsync + atomic rename) BEFORE the risky load/transcribe step; its
  /// presence on the next launch means a prior recovery attempt already STARTED
  /// for that spool, so it is abandoned rather than retried (the one-attempt
  /// guard). Named `<recoverySessionID>.attempt`.
  public static let attemptFileExtension = "attempt"
  /// File extension for a per-spool READINESS-RETRY marker (#2207). Presence means
  /// this spool has already spent its ONE retry for a load that returned while the
  /// engine was not ready, so a second such refusal is terminal. Written durably
  /// BEFORE the attempt marker is cleared, so a crash in between abandons the spool
  /// rather than minting an uncounted retry. Named `<recoverySessionID>.readiness-retry`.
  public static let readinessRetryFileExtension = "readiness-retry"
  /// File extension for a per-spool ESCAPE RECOVERY marker (#2087). Metadata
  /// only — no audio, no text. Its presence on the next launch tells replay that
  /// this spool belongs to a cancelled-but-kept dictation, so the recovered
  /// output becomes a 24-hour pending row rather than permanent History with the
  /// crash-Recovered badge. Named `<recoverySessionID>.escape`.
  ///
  /// A SEPARATE sidecar rather than a field on the spool header, because the
  /// header is written once at capture start and the Escape decision happens at
  /// the end. Rewriting a sealed header mid-session to record a later fact would
  /// put the audio at risk to store metadata.
  public static let escapeMarkerFileExtension = "escape"
  /// File extension for a per-spool DISCARD marker (#1807 §D1). Presence-only,
  /// written durably (temp + fsync + atomic rename + directory sync) BEFORE any
  /// destructive delete once a session's final disposition is "destroy" — a
  /// committed, permanent "never replay this session" decision, independent of
  /// whether the audio unlink itself later succeeds. Named `<recoverySessionID>.discard`.
  public static let discardMarkerFileExtension = "discard"
  /// On-disk format version recorded in the header.
  public static let formatVersion = 1

  /// AES-256 key length in bytes.
  public static let aesKeyByteCount = 32
  /// Reserved nonce counter for the header settings block; audio/marker frames
  /// start at `firstFrameNonceCounter`, so no nonce is reused under one key.
  public static let settingsNonceCounter: UInt64 = 0
  /// First nonce counter used by an audio/marker frame.
  public static let firstFrameNonceCounter: UInt64 = 1

  /// Audio chunk cadence — how often captured samples are flushed to a frame.
  public static let chunkIntervalSeconds: Double = 1.0
  /// Durable-checkpoint cadence (fsync). Also the power-loss tail-loss bound.
  public static let flushIntervalSeconds: Double = 3.0
  /// Stop spooling when free space drops below this, so recovery never consumes
  /// the last disk the heart path needs (History save / ASR temp / model cache).
  public static let lowDiskWatermarkBytes: Int64 = 1_500_000_000
}

// MARK: - Timing Constants

public enum TimingConstants {
  /// How long the target app is given to read our payload before the clipboard
  /// is tidied up.
  ///
  /// Since #2197 this is awaited OFF the delivery path, in `ClipboardCleanup`,
  /// so it no longer delays the dictation's own completion. The value is
  /// deliberately unchanged: measured app read times are 2-38 ms, but that is a
  /// measurement of the fastest Mac we own, and a fixed number here has to be
  /// safe for the slowest one. Once the wait costs the user nothing there is
  /// nothing to buy by shortening it.
  public static let clipboardRestoreDelayMs: Int = 200

  /// How long to let an app settle after activating it, before choosing the
  /// payload to paste into it.
  ///
  /// Same value as `clipboardRestoreDelayMs` and unrelated to it — this one
  /// shared that constant by accident of history until #2197. Separated so that
  /// retuning a clipboard delay cannot silently retune an activation delay
  /// nobody measured.
  public static let activationSettleBeforePasteMs: Int = 200

  /// #1070: how long to let Apple Screen Sharing sync the freshly written local clipboard after
  /// returning to frontmost (`applicationDidBecomeActive:`, measured 19-34 ms across live trials).
  public static let screenSharingClipboardSyncSettleMs: Int = 60

  /// #1070: cumulative monotonic deadline (ms) for Apple Screen Sharing's cooperative focus bounce
  /// plus settle before pasting.
  public static let screenSharingClipboardSyncBudgetMs: Int = 250

  /// Interval between activation-check polls (ms).
  public static let activationPollIntervalMs: Int = 50

  /// Maximum time to wait for target app activation before pasting anyway (ms).
  public static let activationTimeoutMs: Int = 1000

  /// Accessibility permission polling interval (seconds).
  public static let accessibilityPollIntervalSec: Double = 5.0

  /// #4923: Accessibility polling while a Choose Apps repair runs (limited, through the removal
  /// and the re-add), so a quick remove and re-add is not missed between two normal polls.
  public static let accessibilityLimitedRepairPollIntervalSec: Double = 1.0

  /// Maximum recording duration before graceful auto-stop (seconds).
  /// Prevents runaway recordings from consuming unbounded memory/CPU.
  /// AudioCaptureManager has a hard emergency limit at 3660s; this fires earlier and gracefully.
  /// Raised 300→3600 (#1060): 60-minute cap. Memory ~230 MB/copy at 16 kHz mono Float32.
  /// In RELEASE this is always 3600. DEBUG builds honor a `EWDebugMaxRecordingSeconds`
  /// UserDefaults override (>0) so Live UAT can drive the full warning→cap→transcribe
  /// cycle in ~90s instead of an hour; the override cannot exist in release.
  public static var maxRecordingDuration: TimeInterval {
    #if DEBUG
      let override = UserDefaults.standard.double(forKey: "EWDebugMaxRecordingSeconds")
      if override > 0 { return override }
    #endif
    return 3600
  }

  /// Lead time before `maxRecordingDuration` at which the user is warned the
  /// recording is about to auto-stop (seconds). #1060: the 59-minute nudge.
  /// DEBUG-overridable via `EWDebugWarningLeadSeconds` (paired with the cap override).
  public static var maxDurationWarningLeadSeconds: TimeInterval {
    #if DEBUG
      let override = UserDefaults.standard.double(forKey: "EWDebugWarningLeadSeconds")
      if override > 0 { return override }
    #endif
    return 60
  }

  /// Double-press detection window for hands-free recording mode (milliseconds).
  /// Release within this window starts a debounce timer; second press within
  /// this window locks recording. Matches Wispr Flow's proven 500ms constant.
  public static let handsFreeDebounceDelayMs: UInt64 = 500

  /// Audio capture stall-detection window (milliseconds). A capture session that
  /// reports `engine.start` success and installs a tap but delivers zero buffers
  /// within this window fires `onCaptureStalled`. Pre-roll ringbuffer is 1.5s;
  /// healthy cold-start delivers first buffer ~200ms; 800ms is a 4x margin.
  public static let audioCaptureStallWindowMs: Int = 800
}

// MARK: - LLM Constants

public enum LLMConstants {
  /// Maximum concurrent model probes to avoid rate limiting.
  public static let maxConcurrentProbes: Int = 5

  /// Claude's fixed output-token cap (#1710). The Anthropic API REQUIRES
  /// `max_tokens` (probe-verified: omission is rejected with "max_tokens:
  /// Field required"), so Claude cannot use `.providerDefault`. 8,192 is
  /// generous for polish (output ≈ input length); the value exists only
  /// because the API demands a number, not as a policy ceiling.
  public static let claudeMaxOutputTokens: Int = 8192

  /// Floor for Ollama max tokens on non-thinking-capable models (weak/small
  /// models, plain completion models like llama3.2). Actual cap scales with
  /// input length (charCount) to handle long dictations. Kept small so a
  /// rambly small model can't outrun the 15s pipeline timeout.
  public static let ollamaMaxTokens: Int = 256

  /// Floor for Ollama max tokens on thinking-capable models (e.g. Gemma4).
  /// These models emit reasoning into `message.thinking` separately from the
  /// final answer in `message.content`, but the reasoning still counts
  /// against `num_predict`. With the 256 floor, Gemma4's internal reasoning
  /// exhausted the budget and left `message.content` empty on ~50% of polish
  /// calls (#272). 2048 gives thinking models enough headroom to complete
  /// reasoning and emit a clean answer; `done_reason=stop` ends generation
  /// early for short transcripts so latency is bounded.
  public static let ollamaThinkingMaxTokens: Int = 2048
}

public enum FormattingConstants {
  /// Format a duration in seconds as "m:ss".
  public static func formatDuration(_ seconds: TimeInterval) -> String {
    let mins = Int(seconds) / 60
    let secs = Int(seconds) % 60
    return String(format: "%d:%02d", mins, secs)
  }
}
