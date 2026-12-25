import Foundation

/// Execution metrics produced by the pipeline — facts the heart reports.
/// Telemetry, diagnostics, debug UI, and exports all consume the same data.
public struct ExecutionMetrics: Codable, Sendable {
  public var asrLatencySeconds: Double?
  public var llmLatencySeconds: Double?
  package static let automaticPasteDisabledDelivery = "automatic_paste_disabled"

  public var pasteTier: String?
  /// A confirmed intentional clipboard copy, separate from any attempted paste.
  public var deliveryOutcome: String?
  public var pasteLatencyMs: Int?
  /// Cursor-aware insertion (#1785, extended by #1921 and #1980). All eight are
  /// optional and additive, so a transcript written before any of these features
  /// decodes with them nil rather than failing. Shapes and closed-set names only — a wrong-case report carries no
  /// text, and these are what make it answerable:
  ///
  /// - `smartInsertionEnabled`: the setting as frozen for that recording,
  ///   separating "off" from "on but it could not act".
  /// - `caretContextOutcome`: `setting_off` / `no_target` / `unreadable` /
  ///   `read` — where the feature stopped, if it stopped early.
  /// - `repairRules`: the rules the repair proposed, comma-joined
  ///   (`leading_space,case_skipped:not_ordinary_word`). The reason travels
  ///   without the word it applied to.
  /// - `pastePayloadKind`: `legacy` / `repaired`, or nil when no route reached a
  ///   write. What was SUBMITTED, never proof of what landed.
  /// - `languageResolutionSource` / `languageConfidenceBucket` (#1921): WHY the
  ///   language question got the answer it did — `locked` / `engine` /
  ///   `dictation` / `document` / `none`, and a confidence band. Without them
  ///   `case_skipped:language_not_supported` looks identical whether the user
  ///   locked a language, the engine reported one, or the recogniser was unsure.
  ///
  ///   Both stay OPTIONAL, and nil is not the same as `"none"`: `"none"` means
  ///   the app measured and found nothing, nil means the fact was never
  ///   recorded — which is every transcript written before #1921.
  ///
  ///   `public` is required, not preferred: `ExecutionMetrics` is the existing
  ///   public carrier across Core -> Pipeline and Core -> Services.
  public var smartInsertionEnabled: Bool?
  public var caretContextOutcome: String?
  /// #1980. `caretCaptureRetried` is `nil` when this delivery never recorded
  /// the fact (an older transcript, or auto-paste never entered), `false`
  /// when it recorded that no delivery-time retry was needed or possible, and
  /// `true` when a retry was ATTEMPTED — independent of whether it recovered
  /// an element. Combine with `caretContextOutcome` to distinguish "retried
  /// and still nothing" from "retried and recovered". `caretCaptureRetryMs`
  /// is present only when `caretCaptureRetried == true`.
  public var caretCaptureRetried: Bool?
  public var caretCaptureRetryMs: Double?
  public var repairRules: String?
  /// #5556: how the screen read ended (a closed set of names) and whether the text was delivered laid
  /// out as an email. Never what was on the screen, or where.
  public var screenRead: String?
  public var emailLayoutApplied: Bool?
  /// #5556: how many file names were delivered as the window spells them. Nil when the window gave
  /// none. Never the names.
  public var screenFileNames: Int?
  /// #5556: the same for the code names, and what became of the questions about them. Nil also when the app
  /// is not one for code.
  public var screenCodeNames: Int?
  public var screenCodeNameCheck: String?
  /// #5556: the same for the other names of the window, and what became of the questions about them
  /// (a closed set of names). Nil when the window gave none. Never the names.
  public var screenNames: Int?
  public var screenNameCheck: String?
  /// #1946. Present ONLY when the 100 ms casing deadline actually fired, which
  /// is the only time "which step was slow" has an answer. Names and durations,
  /// never text: `casingDeadlinePhase` is a closed-set label and
  /// `casingOracleClosure` names WHICH lookup was in flight (`dictionary` /
  /// `learned` / `name` / `noun`), never the word it was asked about.
  ///
  /// These exist because `oracle_timed_out` was previously applied to any miss
  /// of that deadline, including misses where no oracle ran, which made four
  /// materially different causes indistinguishable in the field.
  public var casingDeadlinePhase: String?
  public var casingLanguageMs: Double?
  public var casingOracleFetchMs: Double?
  public var casingRepairMs: Double?
  public var casingOracleClosure: String?
  public var casingOracleInflightMs: Double?
  public var casingOracleClosuresCompleted: Int?
  public var casingOracleClosureMaxMs: Double?
  public var pastePayloadKind: String?
  /// - `axDeclineReason`: WHY the Tier 1 accessibility route did not deliver, a
  ///   closed set. Nil when it did. `not_attempted_*` values are decided before
  ///   the write is called and are the majority (#1332).
  /// - `axSettability`: both settability answers as one token, so the
  ///   DISAGREEMENT between them can be grouped on without a join.
  public var axDeclineReason: String?
  public var axSettability: String?
  public var languageResolutionSource: String?
  public var languageConfidenceBucket: String?
  public var targetApp: String?
  /// #3423: how the keyboard-focus owner compared with the front app at record start, one of
  /// `agree`, `disagree`, `disagree_kept_front`, `no_element`, `unreadable`; nil on rows written
  /// before it existed. Metadata only.
  public var focusOwnerState: String?
  public var coldStart: Bool
  public var streamingMode: Bool
  public var e2eSeconds: Double?
  public var errorStage: String?
  public var errorCode: String?
  /// AFM polish telemetry (#429; single-prompt since #1072). Populated only for
  /// AFM polish; nil for cloud providers and pre-AFM dictations on disk.
  /// `polishFellBackToRaw` is the FINAL pipeline outcome (filter OR validator),
  /// not just the filter result.
  public var polishFilterTripped: String?
  public var polishFellBackToRaw: Bool?
  /// #1050 honest disaggregation of `polishFellBackToRaw`. Populated for AFM
  /// polish (nil for cloud / pre-#1050 records) and for the #1358 empty-output
  /// recovery (any provider); nil also when polish CHANGED the text (not a
  /// fallback). `no_change` (benign — model returned input unchanged),
  /// `guard_discard` (`EnviousOutputFilter` caught bad output),
  /// `validator_discard` (`validatePolishOutput` caught bad output — invisible to
  /// `polishFilterTripped`), or `empty_output_floor` (#1358 — the limb chain
  /// produced empty text and the wiring delivered a deterministic raw floor).
  /// Invariant: present iff `polishFellBackToRaw == true`.
  public var polishFallbackReason: String?
  /// Deterministic ITN telemetry (#145). Populated per dictation; nil on
  /// pre-#145 transcripts on disk (additive optional Codable, back-compatible).
  /// `itnFloorDelivered` = ITN changed the text AND polish did not deliver a
  /// distinct polished result (disabled/unavailable/rejected) — the user got the
  /// raw-fallback floor. Metadata only (`telemetry-privacy-boundary`).
  public var itnRan: Bool?
  public var itnChanged: Bool?
  public var itnFloorDelivered: Bool?
  public var itnSkipReason: String?
  public var itnLatencyMs: Double?
  public var itnLenBefore: Int?
  public var itnLenAfter: Int?
  /// #2450: what the spoken-punctuation start-word pass did for this take, one of a closed
  /// vocabulary (`disabled`, `unresolved`, `unsupported`, `ran_no_match`, `rewrote`, `timed_out`),
  /// and how many commands it rewrote (both nil on the English route when no start word is configured), the language the routing used
  /// (`en` on the English route) and which resolver rung answered. All nil on transcripts written
  /// before these fields existed (additive optional Codable, back-compatible). A routing fact,
  /// never a precision claim; metadata only (`telemetry-privacy-boundary`).
  public var punctuationStatus: String?
  public var punctuationRulesFired: Int?
  public var punctuationLanguage: String?
  public var punctuationResolutionSource: String?
  /// #2614: the language the deterministic cleanup chain resolved (base code),
  /// which resolver rung answered (`locked` / `engine` / `dictation` / `none`),
  /// and the text rung's confidence bucket. Nil on pre-#2614 transcripts on disk
  /// (additive optional Codable, back-compatible). Metadata only
  /// (`telemetry-privacy-boundary`).
  public var cleanupLanguage: String?
  public var cleanupLanguageSource: String?
  public var cleanupLanguageBucket: String?
  /// #950 tail-trim diagnostic. Populated only for eligible Parakeet batch
  /// successes; nil for streaming, Whisper, non-success, and pre-#950
  /// transcripts on disk (additive optional Codable, back-compatible).
  /// `tailDroppedMs` = trailing audio (ms) the VAD trim discarded after the last
  /// detected word (0 = ran, nothing dropped). `tailHadEnergy` = that discarded
  /// tail was above the dead-air floor (non-dead-air energy, NOT confirmed voice);
  /// nil when `tailDroppedMs == 0` (no tail slice). Metadata only.
  public var tailDroppedMs: Int?
  public var tailHadEnergy: Bool?
  /// #950 tail-preserve recovery + tuning signals. Populated only for eligible
  /// Parakeet batch; nil for streaming / Whisper / non-success / pre-#950
  /// transcripts on disk (additive optional Codable, back-compatible).
  /// `usedTailPreservation`: nil=ineligible, false=eligible-not-preserved,
  /// true=recovered a sustained-voice dropped tail. `recoveredTailMs`: ms appended
  /// back on a fire. `tailVoicedFraction`: sustained-voice ratio [0,1] of the
  /// dropped tail. `tailRefusedReason`: why an eligible tail was refused
  /// (too_short/too_long/low_voiced_fraction/not_filtered/no_tail). Metadata only.
  public var usedTailPreservation: Bool?
  public var recoveredTailMs: Int?
  public var tailVoicedFraction: Double?
  public var tailRefusedReason: String?
  /// #1232 tail-clip telemetry (recalibrated #1236): release-safe classifier + lead
  /// signals carried onto `dictation.completed`. Numbers/booleans only — no audio or text.
  /// All optional (additive Codable, back-compatible with pre-#1232 transcripts on
  /// disk). `tailClipClassification` = asr_complete / suspected_asr_drop / unknown.
  /// `asrLastTokenGapMs` = untranscribed tail on the decoded timeline (headline
  /// ASR-drop metric).
  public var tailClipClassification: String?
  public var captureTrailingSilenceMs: Int?
  public var captureTail200Rms: Double?
  public var captureTail200Peak: Double?
  public var asrInputDurationMs: Int?
  public var asrLastTokenEndMs: Int?
  public var asrLastTokenGapMs: Int?
  public var asrChunked: Bool?
  /// Deterministic post-polish emoji-restore telemetry (#761). Populated for the RESTORING
  /// paths only: Apple on-device (AFM) polish, and local Ollama on the fixed L3 prompt since
  /// #1948. Nil for cloud providers, hosted Ollama, EG-1, no-polish dictations, and pre-#761
  /// transcripts on disk (additive optional Codable, back-compatible).
  /// `emojiInInput` = emoji the converter inserted pre-polish; `emojiDropped` =
  /// glyphs the polish model stripped (Apple Intelligence, or Ollama since #1948);
  /// `emojiRestored` = glyphs the guard re-inserted (== dropped
  /// by construction); `emojiRestoreIncomplete` = restored < dropped (anomaly).
  /// Counts only (`telemetry-privacy-boundary`).
  public var emojiInInput: Int?
  public var emojiDropped: Int?
  public var emojiRestored: Int?
  public var emojiRestoreIncomplete: Bool?
  public var emojiLatencyMs: Double?
  /// #3124 English (UK): `englishSpelling` is `.british` on a take frozen as British and nil
  /// otherwise (additive optional Codable; nil on every older record). `spellingSwaps` is the
  /// swaps the spelling passes made that the chain ACCEPTED; nil when no pass ran. Neither proves
  /// the delivered text is British. Counts only (`telemetry-privacy-boundary`).
  public var englishSpelling: EnglishSpelling?
  public var spellingSwaps: Int?
  /// #1309 effective-path streaming telemetry (Whisper only; nil for
  /// Parakeet and pre-#1309 transcripts on disk — additive optional Codable,
  /// back-compatible). `streamingMode` above is the REQUESTED mode (kernel
  /// capability gate); these describe what actually ran. Metadata only.
  /// `streamingDegradeReason` = none / disabled / auto_language /
  /// model_not_ready / flush_empty / flush_throw. `streamingFinalPath` =
  /// streaming_flush / clean_batch / fallback_batch / failed.
  public var streamingEffective: Bool?
  public var streamingDegradeReason: String?
  public var streamingFinalPath: String?
  public var streamingDecodeCount: Int?
  /// #3801: trailing segments the Whisper silent-tail filter removed from the decode whose text
  /// was released (0 = ran, removed nothing). nil for Parakeet, when no Whisper decode released
  /// text, and on every older record (additive optional Codable). Metadata only.
  public var whisperSilentTailDropped: Int?
  public var streamingCoveredSec: Double?
  public var tailDecodeSec: Double?
  public var maxUnconfirmedWindowSec: Double?
  public var stopWhileDecodeInFlight: Bool?
  /// #1914: whether a SUCCESSFUL Ollama polish ran on Ollama's servers rather
  /// than on this Mac. Nil for every other case — non-Ollama providers, failed
  /// or skipped polish, and pre-#1914 transcripts on disk (additive optional
  /// Codable, back-compatible). Metadata only: this is a boolean about where the
  /// model ran, never the `remote_host` value the daemon reported.
  ///
  /// `false` means the daemon did not report this model as remote. It is not an
  /// independent proof of local execution, and telemetry must not read it as one.
  public var polishRanRemote: Bool?
  /// #4473: the EG-1 size that polished the take, and the local engine's report on its answer.
  /// Additive optionals: an older saved transcript decodes them as nil.
  public var polishModelSize: String?
  public var polishLocalDecode: LocalDecodeStats?
  /// #5393: what became of the polish's fast-lane request; nil when none was asked. Additive
  /// optional: an older saved transcript decodes it as nil.
  public var polishFastOutcome: FastPolishOutcome?
  /// #5394: which OpenAI credential polished the take; nil for every other provider. Additive
  /// optional: an older saved transcript decodes it as nil.
  public var polishOpenAIAuth: OpenAIAuthMode?
  /// #3038: which `validatePolishOutput` guard discarded the polish (`expansion`,
  /// `content_drop`, `question_flip`, `symbol_drop`), nil when the output stood or the fallback
  /// was not a validator's; and the number of slash/backslash tokens the deterministic text
  /// carried when Guard 4 ran. Additive optional Codable, nil on transcripts written before
  /// #3038. Names and counts only, never text.
  public var polishValidatorGuard: String?
  public var symbolTokens: Int?
  /// #1070: why a paste fell back to clipboard-only (`ClipboardFallbackReason.rawValue`), nil for
  /// standard fallback or delivered pastes (additive optional Codable, back-compatible).
  public var clipboardFallbackReason: String?
  /// #5331: why the key paste route did not post (`PasteCGEventFailureReason.rawValue`), and the
  /// stop chord's modifier clear (`none`/`confirmed`/`unconfirmed`). Nil when unknown (additive
  /// optional Codable, back-compatible). Closed labels only.
  public var pasteCGEventFailure: String?
  public var pasteModifierClear: String?
  /// #5331 Phase B: the held-key paste wait (`none`/`released`/`ended_<reason>`) and how long it
  /// waited. Nil when the delivery never asked to wait (additive optional Codable). Closed labels.
  public var pasteKeyWait: String?
  public var pasteKeyWaitMs: Int?

  public init(
    asrLatencySeconds: Double? = nil,
    llmLatencySeconds: Double? = nil,
    pasteTier: String? = nil,
    deliveryOutcome: String? = nil,
    pasteLatencyMs: Int? = nil,
    smartInsertionEnabled: Bool? = nil,
    caretContextOutcome: String? = nil,
    caretCaptureRetried: Bool? = nil,
    caretCaptureRetryMs: Double? = nil,
    repairRules: String? = nil,
    screenRead: String? = nil,
    emailLayoutApplied: Bool? = nil,
    screenFileNames: Int? = nil,
    screenCodeNames: Int? = nil,
    screenCodeNameCheck: String? = nil,
    screenNames: Int? = nil,
    screenNameCheck: String? = nil,
    pastePayloadKind: String? = nil,
    axDeclineReason: String? = nil,
    axSettability: String? = nil,
    languageResolutionSource: String? = nil,
    languageConfidenceBucket: String? = nil,
    targetApp: String? = nil,
    focusOwnerState: String? = nil,
    coldStart: Bool = false,
    streamingMode: Bool = false,
    e2eSeconds: Double? = nil,
    errorStage: String? = nil,
    errorCode: String? = nil,
    polishFilterTripped: String? = nil,
    polishFellBackToRaw: Bool? = nil,
    polishFallbackReason: String? = nil,
    itnRan: Bool? = nil,
    itnChanged: Bool? = nil,
    itnFloorDelivered: Bool? = nil,
    itnSkipReason: String? = nil,
    itnLatencyMs: Double? = nil,
    itnLenBefore: Int? = nil,
    itnLenAfter: Int? = nil,
    punctuationStatus: String? = nil,
    punctuationRulesFired: Int? = nil,
    punctuationLanguage: String? = nil,
    punctuationResolutionSource: String? = nil,
    cleanupLanguage: String? = nil,
    cleanupLanguageSource: String? = nil,
    cleanupLanguageBucket: String? = nil,
    tailDroppedMs: Int? = nil,
    tailHadEnergy: Bool? = nil,
    usedTailPreservation: Bool? = nil,
    recoveredTailMs: Int? = nil,
    tailVoicedFraction: Double? = nil,
    tailRefusedReason: String? = nil,
    tailClipClassification: String? = nil,
    captureTrailingSilenceMs: Int? = nil,
    captureTail200Rms: Double? = nil,
    captureTail200Peak: Double? = nil,
    asrInputDurationMs: Int? = nil,
    asrLastTokenEndMs: Int? = nil,
    asrLastTokenGapMs: Int? = nil,
    asrChunked: Bool? = nil,
    emojiInInput: Int? = nil,
    emojiDropped: Int? = nil,
    emojiRestored: Int? = nil,
    emojiRestoreIncomplete: Bool? = nil,
    emojiLatencyMs: Double? = nil,
    englishSpelling: EnglishSpelling? = nil,
    spellingSwaps: Int? = nil,
    streamingEffective: Bool? = nil,
    streamingDegradeReason: String? = nil,
    streamingFinalPath: String? = nil,
    streamingDecodeCount: Int? = nil,
    whisperSilentTailDropped: Int? = nil,
    streamingCoveredSec: Double? = nil,
    tailDecodeSec: Double? = nil,
    maxUnconfirmedWindowSec: Double? = nil,
    stopWhileDecodeInFlight: Bool? = nil,
    polishRanRemote: Bool? = nil,
    polishModelSize: String? = nil,
    polishLocalDecode: LocalDecodeStats? = nil,
    polishFastOutcome: FastPolishOutcome? = nil,
    polishOpenAIAuth: OpenAIAuthMode? = nil,
    polishValidatorGuard: String? = nil,
    symbolTokens: Int? = nil,
    clipboardFallbackReason: String? = nil
  ) {
    self.asrLatencySeconds = asrLatencySeconds
    self.llmLatencySeconds = llmLatencySeconds
    self.pasteTier = pasteTier
    self.deliveryOutcome = deliveryOutcome
    self.pasteLatencyMs = pasteLatencyMs
    self.smartInsertionEnabled = smartInsertionEnabled
    self.caretContextOutcome = caretContextOutcome
    self.caretCaptureRetried = caretCaptureRetried
    self.caretCaptureRetryMs = caretCaptureRetryMs
    self.repairRules = repairRules
    self.screenRead = screenRead
    self.emailLayoutApplied = emailLayoutApplied
    self.screenFileNames = screenFileNames
    self.screenCodeNames = screenCodeNames
    self.screenCodeNameCheck = screenCodeNameCheck
    self.screenNames = screenNames
    self.screenNameCheck = screenNameCheck
    self.pastePayloadKind = pastePayloadKind
    self.axDeclineReason = axDeclineReason
    self.axSettability = axSettability
    self.languageResolutionSource = languageResolutionSource
    self.languageConfidenceBucket = languageConfidenceBucket
    self.targetApp = targetApp
    self.focusOwnerState = focusOwnerState
    self.coldStart = coldStart
    self.streamingMode = streamingMode
    self.e2eSeconds = e2eSeconds
    self.errorStage = errorStage
    self.errorCode = errorCode
    self.polishFilterTripped = polishFilterTripped
    self.polishFellBackToRaw = polishFellBackToRaw
    self.polishFallbackReason = polishFallbackReason
    self.itnRan = itnRan
    self.itnChanged = itnChanged
    self.itnFloorDelivered = itnFloorDelivered
    self.itnSkipReason = itnSkipReason
    self.itnLatencyMs = itnLatencyMs
    self.itnLenBefore = itnLenBefore
    self.itnLenAfter = itnLenAfter
    self.punctuationStatus = punctuationStatus
    self.punctuationRulesFired = punctuationRulesFired
    self.punctuationLanguage = punctuationLanguage
    self.punctuationResolutionSource = punctuationResolutionSource
    self.cleanupLanguage = cleanupLanguage
    self.cleanupLanguageSource = cleanupLanguageSource
    self.cleanupLanguageBucket = cleanupLanguageBucket
    self.tailDroppedMs = tailDroppedMs
    self.tailHadEnergy = tailHadEnergy
    self.usedTailPreservation = usedTailPreservation
    self.recoveredTailMs = recoveredTailMs
    self.tailVoicedFraction = tailVoicedFraction
    self.tailRefusedReason = tailRefusedReason
    self.tailClipClassification = tailClipClassification
    self.captureTrailingSilenceMs = captureTrailingSilenceMs
    self.captureTail200Rms = captureTail200Rms
    self.captureTail200Peak = captureTail200Peak
    self.asrInputDurationMs = asrInputDurationMs
    self.asrLastTokenEndMs = asrLastTokenEndMs
    self.asrLastTokenGapMs = asrLastTokenGapMs
    self.asrChunked = asrChunked
    self.emojiInInput = emojiInInput
    self.emojiDropped = emojiDropped
    self.emojiRestored = emojiRestored
    self.emojiRestoreIncomplete = emojiRestoreIncomplete
    self.emojiLatencyMs = emojiLatencyMs
    self.englishSpelling = englishSpelling
    self.spellingSwaps = spellingSwaps
    self.streamingEffective = streamingEffective
    self.streamingDegradeReason = streamingDegradeReason
    self.streamingFinalPath = streamingFinalPath
    self.streamingDecodeCount = streamingDecodeCount
    self.whisperSilentTailDropped = whisperSilentTailDropped
    self.streamingCoveredSec = streamingCoveredSec
    self.tailDecodeSec = tailDecodeSec
    self.maxUnconfirmedWindowSec = maxUnconfirmedWindowSec
    self.stopWhileDecodeInFlight = stopWhileDecodeInFlight
    self.polishRanRemote = polishRanRemote
    self.polishModelSize = polishModelSize
    self.polishLocalDecode = polishLocalDecode
    self.polishFastOutcome = polishFastOutcome
    self.polishOpenAIAuth = polishOpenAIAuth
    self.polishValidatorGuard = polishValidatorGuard
    self.symbolTokens = symbolTokens
    self.clipboardFallbackReason = clipboardFallbackReason
  }
}

/// A completed transcript with metadata.
public struct Transcript: Codable, Identifiable, Sendable {
  public let id: UUID
  public let text: String
  public private(set) var polishedText: String?
  public let language: String?
  public let duration: TimeInterval
  public let processingTime: TimeInterval
  public let backendType: ASRBackendType
  public let createdAt: Date
  public private(set) var llmProvider: String?
  public private(set) var llmModel: String?
  /// Exact EG-1 size selected in a saved History polish. Older rows use their take's metrics.
  package private(set) var historyPolishEGOneSize: String?
  public var metrics: ExecutionMetrics?
  /// Links a transcript to its crash-recovery spool (the durable kernel
  /// `SessionID`). On a live transcript it lets the recovery scan dedup — a
  /// spool whose id already appears in History is deleted, never re-transcribed.
  /// On a recovered transcript it records which spool produced it. Optional for
  /// decode-safety: pre-#1063 JSON has no key and decodes to nil (synthesized
  /// Codable, no custom decode). #1063.
  public let recoverySessionID: String?
  /// True when this transcript was reconstructed from a recovered recording
  /// after an abnormal exit — drives the History "Recovered" badge. Optional so
  /// legacy JSON decodes to nil (treated as not-recovered). #1063.
  public let isRecovered: Bool?
  /// True when this recording's input device was VERIFIED REMOVED mid-recording
  /// (`EngineInterruptionCause.isDeviceLoss`) and this transcript is what
  /// survived — drives the History "Interrupted" badge (a crossed-out mic, so it
  /// takes the strictest predicate: the icon must never claim a removal that was
  /// not verified). `false` covers both normal takes and takes interrupted by a
  /// non-removal cause; `nil` means unknown, which is what a spool-recovered
  /// transcript gets (the spool records why the WRITER exited, not why the
  /// recording ended). Optional so pre-#1408 JSON decodes to nil (synthesized
  /// `Codable`, no custom decode). #1408; renamed from `isInterrupted` pre-ship
  /// (grounded review: the old name promised every interruption while the value
  /// carried one).
  public let inputDeviceWasRemoved: Bool?
  /// When the user's cancel shortcut produced this row under Escape Recovery
  /// (#2087). Non-nil means PENDING: restorable until
  /// `AppConstants.pendingTranscriptRetention` after this instant, after which
  /// it is never rendered, restored, searched or counted. `Keep` clears it,
  /// which is what makes the row permanent.
  ///
  /// This is the CLOCK, not the class — a pending row is identified by living
  /// in `AppConstants.pendingTranscriptsDir`, because a nil field is
  /// indistinguishable from an ordinary legacy row and a malformed one decodes
  /// to nil rather than failing. Optional so pre-#2087 JSON decodes rather than
  /// throwing (synthesized `Codable`, no custom decode), matching
  /// `isRecovered` (#1063) and `inputDeviceWasRemoved` (#1408).
  public private(set) var escapeRecoveredAt: Date?
  /// The originating dictation's telemetry take id, persisted so the
  /// restored / kept / expired events can still join the funnel after a
  /// relaunch (#2087). `take_id` is an EPHEMERAL per-take correlation id and is
  /// unrelated to `id`, so it cannot be re-derived later — it is either carried
  /// here or the funnel breaks at exactly the point it exists to measure.
  /// Metadata only; never rendered to the user.
  public let escapeRecoveryTakeID: String?

  /// The file this transcript was IMPORTED from, or nil for a dictation (#2772).
  ///
  /// **One field doing three jobs, deliberately.** It is the flag (non-nil means imported),
  /// the badge's evidence, and the row's DEFAULT title (a rename lives in `customTitle`). A separate `isImported` Boolean beside a name
  /// could disagree with it, and the disagreement would be "is this row an import", which is
  /// the question the badge answers.
  ///
  /// Optional so pre-#2772 JSON decodes to nil rather than throwing (synthesized `Codable`,
  /// no custom decode), matching `isRecovered` (#1063), `inputDeviceWasRemoved` (#1408) and
  /// `escapeRecoveredAt` (#2087).
  public let importedFileName: String?

  /// The name the user gave this import in History (#4611), or nil for the file name.
  /// Optional so older rows decode to nil (synthesized `Codable`, no custom decode). Written
  /// only through `renamed(to:)`. An older build that rewrites the row drops it.
  public private(set) var customTitle: String?

  /// The title History shows: the user's name for the import, else its file name.
  public var displayTitle: String? { customTitle ?? importedFileName }

  /// This import with its title set to `title`, trimmed and capped at 120 characters, the way
  /// a meeting rename is (`MeetingCoordinator.rename`). An empty title goes back to the file
  /// name. A row that is not an import is returned unchanged.
  public func renamed(to title: String) -> Transcript {
    guard isImported else { return self }
    var copy = self
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    copy.customTitle = trimmed.isEmpty ? nil : String(trimmed.prefix(120))
    return copy
  }

  /// Derived output retained even when no AI polish succeeded (#2772).
  ///
  /// **A THIRD text, because two were not enough.** `text` is the raw ASR and `polishedText`
  /// is evidence that an AI polisher ran — six readers treat a non-nil value as exactly that,
  /// from the History badge to the polish-success metric. A file import whose polish was
  /// bypassed, refused or entirely failed still produces a DERIVED document: numbers and
  /// dates formatted, saved words corrected, filler removed. Storing that in `polishedText`
  /// claims an AI polish that did not happen; dropping it loses work the user can see on
  /// screen. It goes here.
  ///
  /// Nil on older rows, and nil for an ordinary dictation, whose deterministic output has
  /// always been carried by the pipeline rather than persisted separately.
  public private(set) var processedText: String? = nil

  /// Speaker-analysis outcome for an imported transcript (#2810, phase 3 of #2807). `nil` on
  /// any pre-#2810 row (synthesized `Codable`, no custom decode) — treated as `.unanalyzed`.
  /// Non-`.labeled` values keep `turns`/`speakerNames` empty; only `mergeSpeakerFields` writes
  /// these three fields together, so a hand-crafted or corrupted row that violates that
  /// invariant should be read as `.unanalyzed` rather than trusted.
  public private(set) var speakerAnalysis: TranscriptSpeakerAnalysis?
  /// `speakerId -> display name`, keys equal to the non-`"unknown"` speakerIds appearing in
  /// `turns`. Defaulted to `"Speaker N"` by `TurnAssembler.defaultSpeakerNames`, overwritten
  /// only by an explicit rename (phase 4).
  public private(set) var speakerNames: [String: String]?
  /// Non-nil only when `speakerAnalysis` is `.labeled`, or `.single` with paragraph times
  /// (#4611 T4, `SingleSpeakerParagraphs`; no `speakerNames` then).
  public private(set) var turns: [Turn]?
  /// Who wrote each person name in `speakerNames` (#4013 r2 item 4): `.manual` for a name the
  /// user typed or picked, `.auto` for one read from the call app. A speaker with no entry has
  /// a generated label ("Speaker N", "You", "Call"). `nil` on rows written before #4013; read
  /// through `speakerNameSource(for:)`, which treats their non-default names as manual.
  public private(set) var speakerNameSources: [String: SpeakerNameSource]?
  /// Names the user wrote that no speaker carries any more (#4013 r3 F2, F3): a speaker that
  /// disappeared on Transcribe again, or could not be matched to one new speaker. Kept, in the
  /// user's spelling, so the rename pick list can offer them again.
  public private(set) var unassignedSpeakerNames: [String]?

  /// Whether this row came from Transcribe a File. Derived, never stored twice.
  public var isImported: Bool { importedFileName != nil }

  /// The EnviousMeet meeting this row is the transcript of, or nil (#3972 §4). Optional so
  /// rows written before #3972 decode to nil (synthesized `Codable`, no custom decode), matching
  /// `importedFileName`. A meeting row is never also an import: `importedFileName` stays nil.
  public let meetingID: UUID?

  /// Whether this row is an EnviousMeet meeting transcript. Derived, never stored twice.
  public var isMeeting: Bool { meetingID != nil }

  /// #3973 C2: the meeting transcription attempt this row came from, so History pairs it only
  /// with that attempt's meeting facts (probable-echo lines, speaker outcomes). Nil on rows
  /// written before attempts: the legacy generation (`MeetingRecord.legacyTranscriptAttemptID`).
  public let meetingTranscriptAttemptID: UUID?

  /// The generation this row belongs to, or nil for a row that is not a meeting's.
  public var meetingTranscriptGeneration: UUID? {
    guard isMeeting else { return nil }
    return meetingTranscriptAttemptID ?? MeetingRecord.legacyTranscriptAttemptID
  }

  /// Which stored text a dictation's History card shows and delivers (#3147 §3.4).
  public enum PreferredVersion: String, Codable, CaseIterable, Sendable {
    /// The polished (or processed) text: the default.
    case polished
    /// The user's words before AI polish (`text`).
    case original
  }

  /// The user's History choice for this dictation; nil means polished. Optional so rows written
  /// before #3147 PR2 decode to nil (synthesized `Codable`). Only History reads it: Copy Last and
  /// Paste Last keep `displayText`.
  public private(set) var preferredVersion: PreferredVersion?

  /// The version History uses for this row.
  public var effectivePreferredVersion: PreferredVersion {
    preferredVersion ?? .polished
  }

  /// The text History shows, previews, searches, copies, pastes, shares and saves for this row.
  /// A dictation that prefers original gives `text`; everything else gives `displayText`.
  /// Imports and meetings keep `displayText`; their own views own their text rules.
  public var historyText: String {
    guard !isImported, !isMeeting else { return displayText }
    return effectivePreferredVersion == .original ? text : displayText
  }

  /// The same row with only its History preference changed.
  public func preferring(_ version: PreferredVersion?) -> Transcript {
    var copy = self
    copy.preferredVersion = version
    return copy
  }

  /// An import's link to its original file (#3147 PR3): ordinary bookmark data for this
  /// non-sandboxed app. Nil for every row imported before PR3 and for every non-import.
  public private(set) var sourceBookmark: Data?
  /// An import's `ImportedSourceIdentity.fingerprint` ("v1:<bytes>:<ms>:<sha256>"), captured
  /// at import. Nil when it could not be read, and for every legacy row.
  public private(set) var sourceFingerprint: String?
  /// Which transcription of this import produced the current text (#3147 PR3): minted at
  /// import and again by Transcribe again with, so a late write from an older attempt
  /// cannot publish onto newer text, even when the text happens to match.
  public private(set) var importAttemptID: UUID?
  /// #5414: the model that wrote `text`, as a `SpeechModelID` raw value. A String, not the enum,
  /// so a value from a newer build cannot fail the whole row. Nil for older rows.
  public private(set) var speechModelRaw: String?
  /// #5414: `ASRIncompleteReason` raw value when `text` does not cover the whole recording.
  public private(set) var incompleteRaw: String?

  public var speechModel: SpeechModelID? { speechModelRaw.flatMap(SpeechModelID.init(stored:)) }
  public var incomplete: ASRIncompleteReason? {
    incompleteRaw.flatMap(ASRIncompleteReason.init(rawValue:))
  }

  /// The same row with only its source link changed.
  public func withSource(bookmark: Data?, fingerprint: String?) -> Transcript {
    var copy = self
    copy.sourceBookmark = bookmark
    copy.sourceFingerprint = fingerprint
    return copy
  }

  /// The same row with only its import attempt changed.
  public func withImportAttempt(_ id: UUID?) -> Transcript {
    var copy = self
    copy.importAttemptID = id
    return copy
  }

  /// This import with its content replaced by `result`, a fresh transcription of the same
  /// file (#3147 PR3, Transcribe again with). Keeps this row's identity: id, creation date,
  /// file name, title, source link and History preference. Replaces every field the transcription
  /// and processing produce, together, and takes `result`'s speaker fields as they are, so
  /// old turn ranges never index the new text.
  public func replacingImportedContent(from result: Transcript, attemptID: UUID) -> Transcript {
    let copy = Transcript(
      id: id, text: result.text, polishedText: result.polishedText, language: result.language,
      duration: duration, processingTime: result.processingTime, backendType: result.backendType,
      createdAt: createdAt, llmProvider: result.llmProvider, llmModel: result.llmModel,
      metrics: result.metrics, importedFileName: importedFileName,
      customTitle: customTitle,
      processedText: result.processedText, speakerAnalysis: result.speakerAnalysis,
      speakerNames: result.speakerNames, turns: result.turns,
      speakerNameSources: result.speakerNameSources,
      unassignedSpeakerNames: result.unassignedSpeakerNames,
      preferredVersion: preferredVersion, sourceBookmark: sourceBookmark,
      sourceFingerprint: sourceFingerprint, importAttemptID: attemptID,
      speechModelRaw: result.speechModelRaw, incompleteRaw: result.incompleteRaw)
    return copy
  }

  public init(
    id: UUID = UUID(),
    text: String,
    polishedText: String? = nil,
    language: String? = nil,
    duration: TimeInterval = 0,
    processingTime: TimeInterval = 0,
    backendType: ASRBackendType = .parakeet,
    createdAt: Date = Date(),
    llmProvider: String? = nil,
    llmModel: String? = nil,
    metrics: ExecutionMetrics? = nil,
    recoverySessionID: String? = nil,
    isRecovered: Bool? = nil,
    inputDeviceWasRemoved: Bool? = nil,
    escapeRecoveredAt: Date? = nil,
    escapeRecoveryTakeID: String? = nil,
    importedFileName: String? = nil,
    customTitle: String? = nil,
    processedText: String? = nil,
    speakerAnalysis: TranscriptSpeakerAnalysis? = nil,
    speakerNames: [String: String]? = nil,
    turns: [Turn]? = nil,
    speakerNameSources: [String: SpeakerNameSource]? = nil,
    unassignedSpeakerNames: [String]? = nil,
    meetingID: UUID? = nil,
    meetingTranscriptAttemptID: UUID? = nil,
    preferredVersion: PreferredVersion? = nil,
    sourceBookmark: Data? = nil,
    sourceFingerprint: String? = nil,
    importAttemptID: UUID? = nil,
    speechModelRaw: String? = nil,
    incompleteRaw: String? = nil
  ) {
    precondition(
      meetingID == nil || importedFileName == nil,
      "A transcript is never both a meeting and an imported file (#3972)")
    self.id = id
    self.text = text
    self.polishedText = polishedText
    self.language = language
    self.duration = duration
    self.processingTime = processingTime
    self.backendType = backendType
    self.createdAt = createdAt
    self.llmProvider = llmProvider
    self.llmModel = llmModel
    self.metrics = metrics
    self.recoverySessionID = recoverySessionID
    self.isRecovered = isRecovered
    self.inputDeviceWasRemoved = inputDeviceWasRemoved
    self.escapeRecoveredAt = escapeRecoveredAt
    self.escapeRecoveryTakeID = escapeRecoveryTakeID
    self.importedFileName = importedFileName
    self.customTitle = customTitle
    self.processedText = processedText
    self.speakerAnalysis = speakerAnalysis
    self.speakerNames = speakerNames
    self.turns = turns
    self.speakerNameSources = speakerNameSources
    self.unassignedSpeakerNames = unassignedSpeakerNames
    self.meetingID = meetingID
    self.meetingTranscriptAttemptID = meetingTranscriptAttemptID
    self.preferredVersion = preferredVersion
    self.sourceBookmark = sourceBookmark
    self.sourceFingerprint = sourceFingerprint
    self.importAttemptID = importAttemptID
    self.speechModelRaw = speechModelRaw
    self.incompleteRaw = incompleteRaw
  }

  /// A copy promoted to permanent History: the clock is cleared, everything else is
  /// preserved. Idempotent — promoting an already-permanent row returns an equal value.
  ///
  /// **A value copy, not a field list.** Both of these used to name every field, which is two
  /// places for a field added later to be silently dropped — and #2772 added one, so that was
  /// not hypothetical. Copying the whole value and changing only what the operation is ABOUT
  /// preserves a new field automatically, with no test to remember to write. Found by Codex,
  /// which also pointed out that the doc comment here had promised a preservation test I had
  /// not built.
  public func promotedFromPending() -> Transcript {
    var copy = self
    copy.escapeRecoveredAt = nil
    return copy
  }

  /// The same row with an import's finished document filled in, everything else preserved.
  ///
  /// #2772: a file import saves its RAW words BEFORE polish and updates the SAME id when the
  /// cleanup lands, so the words survive the app dying mid-clean. `text` is untouched by
  /// construction — overwriting the original with derived output is the one thing this
  /// feature promises not to do, on the screen that says "Original kept".
  ///
  /// **`wasPolished` decides whether this row carries AI EVIDENCE.** A run whose polish was
  /// bypassed or failed everywhere still has a document worth keeping, and it lands in
  /// `processedText` with no provider credited. Writing it to `polishedText` gave a History
  /// row a sparkle badge, a "Polished Transcript" heading and a polish-success metric for
  /// work that never ran. Found by the cloud review of PR #2786; recovery already followed
  /// this rule (`RecoverySpoolReplayer`).
  public func withImportResult(
    _ output: String, wasPolished: Bool, llmProvider: String?, llmModel: String?
  ) -> Transcript {
    var copy = self
    copy.processedText = output
    copy.polishedText = wasPolished ? output : nil
    copy.llmProvider = wasPolished ? llmProvider : nil
    copy.llmModel = wasPolished ? llmModel : nil
    return copy
  }

  package func withMeetingWordCorrections(_ text: String, turns: [Turn]) -> Transcript {
    var copy = self
    copy.processedText = text
    copy.turns = turns
    return copy
  }

  /// Applies a successful History polish to an existing row. The new derived turns come
  /// from the same original ranges as the current turns. Speaker names and original words
  /// remain on this row, so independent changes such as a rename or a relink are preserved.
  package func keepingHistoryPolish(
    _ output: String, turns cleanedTurns: [Turn]?, provider: LLMProvider, model: String,
    egOneSize: EGOneSize?
  ) -> Transcript? {
    guard provider != .none, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return nil }
    var copy = self
    if let turns {
      guard let cleanedTurns, cleanedTurns.count == turns.count,
        zip(turns, cleanedTurns).allSatisfy({ original, cleaned in
          original.id == cleaned.id && original.speakerId == cleaned.speakerId
            && original.startMs == cleaned.startMs && original.endMs == cleaned.endMs
            && original.originalTextRange == cleaned.originalTextRange
            && original.granularity == cleaned.granularity
        })
      else { return nil }
      copy.turns = cleanedTurns
    } else if cleanedTurns != nil {
      return nil
    }
    copy.polishedText = output
    copy.llmProvider = provider.rawValue
    copy.llmModel = model
    copy.historyPolishEGOneSize = egOneSize?.rawValue
    if !isImported && !isMeeting { copy.preferredVersion = .polished }
    return copy
  }

  /// The text to display: the AI-polished words if any, then a derived document if one was
  /// kept, then the raw words. The middle rung is #2772's: an import with no successful
  /// polish still has formatting and saved-word corrections worth showing.
  public var displayText: String {
    polishedText ?? processedText ?? text
  }

  /// The same row with a fresh speaker-analysis result merged in (#2810, phase 3 of #2807).
  ///
  /// TWO CALLERS, one shared invariant enforcement. The speaker-fields write (`explicitRename:
  /// nil`) PRESERVES an existing name for any speakerId still present in `newTurns`, REMOVES a
  /// name whose speakerId no longer appears (a retired id from a prior pass), and FILLS a
  /// newly-appearing speakerId from `TurnAssembler.defaultSpeakerNames(for: newTurns)` —
  /// computed HERE, never taken as a caller-supplied dictionary, so a caller cannot pass an
  /// incomplete map and silently drop a surviving speakerId's name (found by chunk review).
  /// A future phase-4 rename write (`explicitRename: (id, name)`) applies the same
  /// preserve/retire/fill pass first, then OVERWRITES exactly the named speakerId's entry —
  /// the one deliberate exception to "never overwrite," scoped to a single id an explicit
  /// user action named.
  ///
  /// A non-`.labeled` analysis clears both `turns` and `speakerNames`, matching the invariant
  /// that `turns` is non-nil only when `speakerAnalysis == .labeled`; the one exception is
  /// `.single` with paragraph turns (#4611 T4), which keeps its turns and no names.
  ///
  /// #4013: provenance moves with each name. A name the user wrote whose speaker is retired, or
  /// cleared with a non-`.labeled` analysis, is kept in `unassignedSpeakerNames` rather than
  /// lost; an explicit rename is manual whatever its spelling, and a rename to a kept name
  /// takes it out of that list.
  public func mergingSpeakerFields(
    analysis: TranscriptSpeakerAnalysis, turns newTurns: [Turn]?,
    explicitRename: (speakerId: String, name: String)? = nil
  ) -> Transcript {
    var copy = self
    copy.speakerAnalysis = analysis
    // #4611 T4: one voice keeps its paragraph turns (`SingleSpeakerParagraphs`) for their
    // times, with no speaker names: there is nobody to tell apart or rename.
    if case .single = analysis, let newTurns {
      copy.unassignedSpeakerNames = Self.keepingNames(
        unassignedSpeakerNames, adding: manualNames(of: speakerNames?.keys.sorted() ?? []))
      copy.turns = newTurns
      copy.speakerNames = nil
      copy.speakerNameSources = nil
      return copy
    }
    guard case .labeled = analysis, let newTurns else {
      copy.unassignedSpeakerNames = Self.keepingNames(
        unassignedSpeakerNames, adding: manualNames(of: speakerNames?.keys.sorted() ?? []))
      copy.turns = nil
      copy.speakerNames = nil
      copy.speakerNameSources = nil
      return copy
    }
    copy.turns = newTurns

    let survivingSpeakerIDs = Set(newTurns.map(\.speakerId)).subtracting([
      TurnAssembler.unknownSpeakerID, TurnAssembler.bothSpeakersID,
    ])
    // Only the names that will actually remain ON SCREEN after this merge — a RETIRED
    // speakerId's old number is free to reuse, but a SURVIVING one's number must never be
    // handed to a different, newly-appearing speaker (found by cloud review).
    let preservedNames = survivingSpeakerIDs.reduce(into: [String: String]()) { result, id in
      if let existing = speakerNames?[id] { result[id] = existing }
    }
    let defaultNames = TurnAssembler.defaultSpeakerNames(
      for: newTurns, existingNames: preservedNames)
    var mergedNames: [String: String] = [:]
    for speakerID in survivingSpeakerIDs {
      mergedNames[speakerID] = preservedNames[speakerID] ?? defaultNames[speakerID]
    }
    var sources: [String: SpeakerNameSource] = [:]
    for speakerID in survivingSpeakerIDs {
      if let source = speakerNameSource(for: speakerID) { sources[speakerID] = source }
    }
    let retired = (speakerNames?.keys.sorted() ?? []).filter { !survivingSpeakerIDs.contains($0) }
    var kept = Self.keepingNames(unassignedSpeakerNames, adding: manualNames(of: retired))
    if let explicitRename, survivingSpeakerIDs.contains(explicitRename.speakerId) {
      mergedNames[explicitRename.speakerId] = explicitRename.name
      sources[explicitRename.speakerId] = .manual
      kept = kept?.filter { $0 != explicitRename.name }
    }
    copy.speakerNames = mergedNames
    copy.speakerNameSources = sources
    copy.unassignedSpeakerNames = kept?.isEmpty == true ? nil : kept
    return copy
  }

  /// Adopts another row's speaker fields VERBATIM — no retire/fill logic, unlike
  /// `mergingSpeakerFields`, because the caller already knows `other` holds the CURRENT,
  /// correct values and is only carrying them onto a copy whose non-speaker fields (text,
  /// polish credit) just changed (#2811, phase 4 of #2807). `FileImportCoordinator
  /// .savePolishedToHistory` needs this: its own cached row snapshot can be stale relative to
  /// a rename or a background turn-storage pass that landed on the live row since that
  /// snapshot was taken, and `withImportResult` alone would silently carry the STALE fields
  /// forward, reverting whatever the live row had just gained.
  /// The same row with only its speaker-name fields replaced; used by the reconciliation in
  /// `TranscriptSpeakerReconciliation.swift`, which decides them.
  func withSpeakerNameFields(
    names: [String: String]?, sources: [String: SpeakerNameSource]?, unassigned: [String]?
  ) -> Transcript {
    var copy = self
    copy.speakerNames = names
    copy.speakerNameSources = sources
    copy.unassignedSpeakerNames = unassigned?.isEmpty == true ? nil : unassigned
    return copy
  }

  public func carryingSpeakerFields(from other: Transcript) -> Transcript {
    var copy = self
    copy.speakerAnalysis = other.speakerAnalysis
    copy.speakerNames = other.speakerNames
    copy.turns = other.turns
    copy.speakerNameSources = other.speakerNameSources
    copy.unassignedSpeakerNames = other.unassignedSpeakerNames
    return copy
  }
}
