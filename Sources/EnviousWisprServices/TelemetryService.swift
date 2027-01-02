import EnviousWisprCore
import Foundation

#if DEBUG
  /// Captured-for-test snapshot of a top-level telemetry emission.
  ///
  /// Typed buckets (not `[String: Any]`) so the hook signature is Swift 6
  /// `Sendable`. Debug-only: the entire observation seam is compiled out of
  /// release builds, so the struct itself lives inside the same `#if DEBUG`
  /// region as `testEventHook`. Fields are read by `@testable` tests.
  public struct CapturedTelemetryEvent: Sendable, Equatable {
    public let name: String
    public let stringProps: [String: String]
    public let intProps: [String: Int]
    public let doubleProps: [String: Double]
    public let boolProps: [String: Bool]

    public init(
      name: String,
      stringProps: [String: String] = [:],
      intProps: [String: Int] = [:],
      doubleProps: [String: Double] = [:],
      boolProps: [String: Bool] = [:]
    ) {
      self.name = name
      self.stringProps = stringProps
      self.intProps = intProps
      self.doubleProps = doubleProps
      self.boolProps = boolProps
    }

    /// #3546 §3.7 T1: the same event with the model keys COPIED from the dictionary the
    /// emitter hands the SDK, so a hook test fails when an emitter stops merging them.
    public func withModelProperties(_ properties: [String: Any]) -> CapturedTelemetryEvent {
      var strings = stringProps
      var bools = boolProps
      for key in ASRModelAttribution.telemetryKeys {
        strings.removeValue(forKey: key)
        bools.removeValue(forKey: key)
        if let value = properties[key] as? String { strings[key] = value }
        if let value = properties[key] as? Bool { bools[key] = value }
      }
      return CapturedTelemetryEvent(
        name: name, stringProps: strings, intProps: intProps, doubleProps: doubleProps,
        boolProps: bools)
    }
  }
#endif

extension Dictionary where Key == String, Value == Any {
  /// #3546 §3.7 T1: adds the model keys; `nil` adds nothing (unknown model).
  mutating func addModelAttribution(_ model: ASRModelAttribution?) {
    guard let model else { return }
    merge(model.telemetryProperties) { _, new in new }
  }
}

/// Telemetry Bible Phase 4 (#1173): which user action triggered an API-key
/// validation pass. Threaded into `validateKeyAndDiscoverModels` (defaulted to
/// `.modelDiscovery`); only Save-button validation passes `.save`.
public enum ApiKeyValidationSource: String, Sendable {
  case save
  case modelDiscovery = "model_discovery"
  /// #4721: the automatic check of a saved key when the app starts, never a person's action.
  case launch
}

/// #1464 — the root cause behind one crash-recovery attempt's `recovery.completed`
/// event. Closed + typed root-cause diagnostics. (#1755 settled the
/// retain-vs-delete policy at Gate 2 — every concluded live ending discards —
/// dissolving #1464's data-gated Phase 3; the typed causes remain for field
/// diagnosis of the crash-only replay population.) Privacy:
/// a category only — the underlying `NSError` domain/code/description is classifier
/// INPUT and is NEVER emitted (`sentry-operations.md` telemetry-privacy boundary).
/// `CaseIterable` so the channel-inventory tests can assert completeness against
/// the ENUM rather than against a hand-maintained count (#2087). A literal total
/// goes stale silently: adding a case leaves the old number matching the old
/// list, so the guard meant to catch the addition passes through it.
public enum RecoveryTelemetryReason: String, Sendable, CaseIterable {
  case keyMissing = "key_missing"
  case keyReadFailed = "key_read_failed"
  /// A spool file/header read THREW before a `RecoveredSpool` existed.
  case reconstructionFailed = "reconstruction_failed"
  /// Reconstruction returned no authenticated sample prefix.
  case emptyOrUnreadableSamples = "empty_or_unreadable_samples"
  case modelLoadFailed = "model_load_failed"
  case transcribeError = "transcribe_error"
  case emptyText = "empty_text"
  case saveFailed = "save_failed"
  case markerWriteFailed = "marker_write_failed"
  case markerClearFailed = "marker_clear_failed"
  case attemptAlreadySpent = "attempt_already_spent"
  /// #2087 — an Escape Recovery marker was present but unreadable, undecodable,
  /// of an unknown version, or named for a different session. The spool is
  /// discarded rather than recovered as an ordinary crash rescue, because doing
  /// the latter would create a permanent History row for a dictation the user
  /// cancelled. Expected to be ~0; a non-zero rate means marker writes or the
  /// format are broken, not that users are hitting a normal path.
  case malformedEscapeMarker = "malformed_escape_marker"
  /// #2087 — an escape recovery whose 24-hour window had already elapsed before
  /// the app got a chance to replay it (a Mac left off over a weekend). Discarded
  /// without decrypting or transcribing: read-time expiry would refuse to show
  /// the row anyway, so producing it would waste the engine and, on a BYOK
  /// provider, the user's own money. Expected and benign — NOT a defect.
  case escapeRecoveryExpired = "escape_recovery_expired"
  /// #1707 Phase 3 — a Keychain read returned a transient OSStatus (device
  /// locked / keychain daemon not yet unlocked); the spool is retained and
  /// retried, not deleted. Bypass, not Failure.
  case keychainTransient = "keychain_transient"
}

/// Where the user got a held recovery back from (#2087).
///
/// A closed set because the funnel's whole question is which door people use:
/// the three-second pill, or History hours later. A free-form string would let
/// a future call site invent a third value and silently split the series.
public enum EscapeRecoveryRestoreSource: String, Sendable, CaseIterable {
  case pill
  case history
}

/// How a restored recovery actually reached the user (#2087).
///
/// Closed for the same reason as the source above: `paste_result` is a funnel
/// dimension, and an invented label splits the series silently.
public enum EscapeRecoveryPasteResult: String, Sendable, CaseIterable {
  /// The paste route delivered: a verified direct insertion or a gated key or menu paste dispatch
  /// (#3437: measured from the dictation cascade; it does not prove every key paste landed, a later
  /// observed miss is `paste.landing_retained` with `origin=escape_recovery_undo`). Before #3437 the
  /// pill reported this when the keystroke was merely attempted; split by version.
  case pasted
  /// The cascade ended on the clipboard (target gone, unreachable, or Accessibility refused), so
  /// the text went to the clipboard instead. Still a restore — the user has their words back.
  case clipboardOnly = "clipboard_only"
}

// No `failed` case, deliberately. `escape_recovery.restored` MEANS the user got
// the text back; a restore that reached neither the target nor the clipboard did
// not happen, and emitting it here would inflate the numerator of the one ratio
// this funnel exists to compute. A failure to deliver belongs on its own event,
// not as a value of a success.

/// #1464 — the narrow failure CLASS behind a transcription-stage recovery failure,
/// the prime Camp B (good audio, transient hiccup) suspects. Starts deliberately
/// narrow (D-030 / plan §3.2): widen only when Phase 2 producer tests prove a new
/// class stays distinguishable after the ASR XPC wrapper collapses decode errors.
/// The `NSError` domain/code is the classifier INPUT, never emitted.
/// Why a `load_returned_not_ready` failure did or did not get its one retry
/// (#2207). Without this the retry bound is unmeasurable: `outcome` alone cannot
/// separate a first refusal that was GRANTED a retry from a second that was
/// terminal, and both persistence-failure branches report `deferred` too.
public enum RecoveryRetryDisposition: String, Sendable {
  /// The retry marker committed and the attempt marker cleared. Outcome
  /// `deferred`, and the spool is genuinely eligible again.
  case granted
  /// The retry marker was already present, so this refusal is terminal. Outcome
  /// `failed`. This is the bound doing its job, NOT a regression.
  case exhausted
  /// The retry-marker write or the attempt-marker clear failed. Outcome
  /// `deferred`, but on the next-launch-only route: the surviving attempt marker
  /// makes the next launch abandon before any load or transcription.
  case persistenceFailed = "persistence_failed"
}

public enum RecoveryFailureClass: String, Sendable {
  case xpcUnreachable = "xpc_unreachable"
  case cancelled
  case notReady = "not_ready"
  // #2132: ASR classification filled a residual that was 100% of genuine recovery
  // failures (18 events / 30d to 2026-08-19). Historical classifications remain
  // declared; current mappings live in `recoveryFailureClass(for:)` in
  // `EnviousWisprASR`, which can inspect its module-internal error families.
  // VERSION FLOOR: installs below the release carrying this keep emitting
  // `other`, so any query spanning the boundary needs an `app_version`
  // dimension — `analytics-operations.md` RULE:
  // enum-backed-properties-carry-retired-vocabularies-split-by-version. Reading
  // the drop in `other` as a behaviour change is the #1813 defect.
  // `asr_` prefixed deliberately: `transcription_failed` is ALREADY a
  // daily-report metric key for a different concept
  // (`workers/daily-report/test/report.test.js`). Different field, so no
  // functional collision — but one token meaning two things in a wire
  // vocabulary is cheap to avoid now and expensive to undo after it ships.
  case transcriptionFailed = "asr_transcription_failed"
  /// #3735: the transcribe.cpp Whisper engine's model load or decode failed
  /// (`TranscribeCppWhisperError`). Builds before #3735 report `whisperkit_model_load`
  /// and `other` for the same slot.
  case whisperModelLoad = "whisper_model_load"
  case whisperTranscription = "whisper_transcription"
  case parakeetModelLoad = "parakeet_model_load"
  case parakeetTranscription = "parakeet_transcription"
  case xpcTransport = "xpc_transport"
  /// #2221: the helper received the request but had no admitted model, so it
  /// never decoded the recovered audio. This gets the same bounded readiness
  /// retry as `loadReturnedNotReady`, while genuine transport failures remain
  /// terminal.
  case xpcModelNotLoaded = "xpc_model_not_loaded"
  /// #2207: the engine's load returned NORMALLY and its readiness projection was
  /// still false. Distinct from `notReady`, which is a DETERMINISTIC refusal at
  /// the load site with no model admitted — conflating the two restores the #2132
  /// deletion, because only this one is transient enough to earn a retry. Same
  /// version floor as the classifications introduced by #2132.
  case loadReturnedNotReady = "load_returned_not_ready"
  case managerNotOwned = "manager_not_owned"
  case other
}

/// #1946 chunk 2. Which side of the retry deadline's single-claim race won.
public enum ASRRetryDeadlineResolution: String, Sendable {
  /// The decode returned and claimed the wrapper's continuation.
  case operationReturned = "operation"
  /// The timer claimed first and the decode was abandoned.
  case timedOut = "timeout"
}

/// #1946 chunk 2. What the kernel then did with that outcome.
public enum ASRRetryDeadlineDisposition: String, Sendable {
  /// A transcript came back and was stamped as this take's result.
  case accepted
  /// The attempt reached the acceptance point with no transcript to accept.
  case rejected
  /// A newer session had already started, so the result was discarded unread.
  case stale
  /// The take was abandoned before the retry resolved.
  case abandoned
}

/// Thin wrapper — type-safe event names, no business logic.
/// Limb: observes facts from domain objects, publishes to PostHog.
@MainActor
public final class TelemetryService {
  public static let shared = TelemetryService()
  private var settingsHelpCaptureBudget = SettingsHelpCaptureBudget()
  private var livePreviewMissingBudget = LivePreviewMissingBudget()
  private init() {
    takeStages = TakeStageLedger()
    postHogLane = .shared
    feedbackRefusalCaptureAvailable = { ObservabilityBootstrap.isUsageCaptureRunning }
    feedbackRefusalCapture = nil
  }

  private let feedbackRefusalCaptureAvailable: @MainActor () -> Bool
  private let feedbackRefusalCapture: (@MainActor ([String: Any]) -> Void)?
  /// #4930: every PostHog capture and the flush request run on this lane, never on the main
  /// thread, because the SDK writes each event to disk on the calling thread.
  private let postHogLane: PostHogLane

  /// Internal injection so a test can drive the real fold against an isolated
  /// ledger instead of the shared service (#1413), and optionally an isolated
  /// diagnostics diary (#3269).
  init(
    takeStages: TakeStageLedger, diagnosticsDiary: DiagnosticsDiary? = nil,
    feedbackRefusalCaptureAvailable: @escaping @MainActor () -> Bool = {
      ObservabilityBootstrap.isUsageCaptureRunning
    },
    feedbackRefusalCapture: (@MainActor ([String: Any]) -> Void)? = nil,
    postHogLane: PostHogLane = .shared
  ) {
    self.takeStages = takeStages
    self.postHogLane = postHogLane
    self.diagnosticsDiary = diagnosticsDiary
    self.feedbackRefusalCaptureAvailable = feedbackRefusalCaptureAvailable
    self.feedbackRefusalCapture = feedbackRefusalCapture
  }

  /// #3269: the local diagnostics diary. Nil until `activateDiagnosticsDiary()`, so the shared
  /// instance and test instances never touch production storage on their own.
  private(set) var diagnosticsDiary: DiagnosticsDiary?

  /// #3269: starts the production diary once, at app launch, whatever the privacy switches say.
  /// It only records locally; nothing leaves the Mac unless the user ticks "Include diagnostics"
  /// on a feedback report. Idempotent.
  public func activateDiagnosticsDiary() {
    guard diagnosticsDiary == nil else { return }
    let diary = DiagnosticsDiary.production()
    diagnosticsDiary = diary
    diary.activate()
  }

  /// #3269: the pruned diary as JSON for a feedback report's preview and attachment, or nil when
  /// it is empty or unavailable.
  public func diagnosticsSnapshot() async -> Data? {
    await diagnosticsDiary?.snapshot()
  }

  /// #3269: hands one dictation row to the diary. The projection runs here; the disk work runs on
  /// the diary's own queue. The vendor payload is not changed.
  private func recordInDiagnosticsDiary(_ source: DiagnosticsDiary.Source, _ props: [String: Any]) {
    guard let diagnosticsDiary,
      let event = DiagnosticsDiary.event(source: source, properties: props)
    else { return }
    diagnosticsDiary.record(event)
  }

  /// #4443: hands one settled meeting summary attempt to the local diagnostics diary so failed
  /// summaries stay diagnosable even when usage metrics are off.
  private func recordMeetingSummaryInDiagnosticsDiary(_ props: [String: Any]) {
    guard let diagnosticsDiary,
      let event = DiagnosticsDiary.meetingSummaryEvent(properties: props)
    else { return }
    diagnosticsDiary.recordMeetingSummary(event)
  }

  /// #5331: writes one record-chord key-up clear to the local diagnostics diary only (no vendor
  /// row), so a cancelled or empty take's clear stays diagnosable.
  package func recordChordModifierClear(role: ShortcutRole, receipt: ModifierReleaseGate.Receipt) {
    diagnosticsDiary?.recordChordModifierClear(
      role: role.rawValue, receipt: receipt.telemetryLabel)
  }

  /// #2958: per-take record-start summary, opened at `dictation.started`, written by the
  /// VAD marker calls and optional per-take facts (other-audio hold #1413, EG-1 prompt
  /// selection #3111), consumed by `dictation.terminal`. Owner of the rules:
  /// `TakeStageLedger`.
  let takeStages: TakeStageLedger

  #if DEBUG
    /// Test-only observation seam for selected telemetry emissions.
    /// Each emitter owns when it fires and which typed property buckets it exposes;
    /// callers must not infer one hook call per facade call. Nil in release builds;
    /// tests use it to inspect the typed projection exposed alongside normal capture.
    public var testEventHook: (@Sendable (CapturedTelemetryEvent) -> Void)?
    /// #2997: the COMPLETE property dictionary an emitter hands the SDK, untyped, for a
    /// privacy allowlist that must see every value whatever its type. The typed hook above
    /// drops anything that is not a String, Int, Double or Bool, so an array or a nested
    /// dictionary could reach PostHog while staying invisible to every asserted bucket.
    /// Opt-in per emitter: `snippetsImported` calls it; add others as their contracts need.
    public var testRawPropertiesHook: (@Sendable (String, [String: Any]) -> Void)?
  #endif

  // MARK: - Observation Layer (reads domain objects)

  /// Called by the former root state when a pipeline completes. Reads Transcript + ExecutionMetrics.
  public func reportDictationCompleted(
    transcript t: Transcript, inputMode: String,
    // #3546 §3.7 T1: the take's model, paired with its take id at the
    // accepted terminal; nil omits the keys.
    model: ASRModelAttribution?,
    recordingSeconds: Double? = nil, stopReason: String? = nil,
    historySaveStatus: String? = nil, historySaveErrorClass: String? = nil,
    historyCommitQueueMs: Int? = nil, historyCommitMs: Int? = nil,
    selectedTransport: String? = nil, effectiveTransport: String? = nil,
    routeReason: String? = nil, routeFallbackReason: String? = nil,
    inputSelectionMode: String? = nil, outputTransport: String? = nil,
    routeResolutionSource: String? = nil,
    inputResolutionSource: String? = nil,
    // #1434: capture-health facts + degraded-lead salvage marker. Hardware-
    // class numbers and flags only (telemetry-privacy-boundary).
    captureNativeRateHz: Double? = nil, captureRingDropCount: Int? = nil,
    captureConverterErrorCount: Int? = nil, captureZeroOutputCount: Int? = nil,
    captureRateDivergenceDetected: Bool? = nil, captureFormatStabilized: Bool? = nil,
    captureRebuiltForFormat: Bool? = nil, captureNativeChannelCount: Int? = nil,
    captureInputChannel: Int? = nil,
    salvagedLeadTrimMs: Int? = nil,
    // #1408: present only on a salvaged completion — WHICH interruption cut the
    // recording short. `stop_reason` already says an interruption ended it; this
    // says which one. Low-cardinality reason string.
    interruptedBy: String? = nil,
    // #1707: present only when this dictation survived a live ASR/XPC-helper
    // crash — always `rewarm_succeeded` here, since a failed/cancelled salvage
    // never reaches a completed transcript (it floors to `.asrInterrupted` or
    // `.cancelled` instead, reported via the Sentry capture in
    // `KernelLifecycleTelemetrySink`, not this PostHog event).
    asrSalvageOutcome: String? = nil,
    // #1707 Phase 2: present only for a dictation rescued by the one live
    // retry over a post-capture decode failure — always `retry_succeeded`
    // here, since a `.retryExhausted`/preempted retry never reaches a
    // completed transcript.
    asrRetryOutcome: String? = nil,
    /// #1846: which dictation this completion belongs to. Forwarded to both
    /// events this function fans out to, so one argument covers
    /// `dictation.completed` and `llm.polish_completed`.
    takeID: String? = nil,
    /// #3195: `hit` / `miss_key` / `none` for a completed live Apple polish. Rides
    /// `llm.polish_completed` only; nil omits.
    afmPrewarm: String? = nil,
    /// #5109: `configured` / `skip_polish` frozen on the minted take; nil omits.
    polishIntent: String? = nil,
    /// #5414: the take's speech model ID (`cohere-large`, `cohere-small`) and why its text may not
    /// cover the whole recording (`cut_short`, `repeated`). Closed values, never text; nil omits.
    speechModel: String? = nil,
    asrIncomplete: String? = nil
  ) {
    let m = t.metrics
    // #2958 phase 2: the ASR and paste facts ride the terminal row. Each block
    // is present exactly when its retired row (`asr.completed`,
    // `paste.completed`) used to fire, so the population a reader counts by
    // `asr_char_count` or `paste_latency_ms` is the one it counted by event name.
    let asrFold: AsrCompletionTelemetry? = m.flatMap { m in
      guard m.asrLatencySeconds != nil else { return nil }
      return AsrCompletionTelemetry(
        coldStart: m.coldStart, charCount: t.text.count,
        tailDroppedMs: m.tailDroppedMs, tailHadEnergy: m.tailHadEnergy,
        usedTailPreservation: m.usedTailPreservation, recoveredTailMs: m.recoveredTailMs,
        tailVoicedFraction: m.tailVoicedFraction, tailRefusedReason: m.tailRefusedReason,
        tailClipClass: m.tailClipClassification,
        captureTrailingSilenceMs: m.captureTrailingSilenceMs,
        captureTail200Rms: m.captureTail200Rms, captureTail200Peak: m.captureTail200Peak,
        asrInputDurationMs: m.asrInputDurationMs, asrLastTokenEndMs: m.asrLastTokenEndMs,
        asrLastTokenGapMs: m.asrLastTokenGapMs, asrChunked: m.asrChunked,
        // #1309: requested restated from the metrics' streamingMode only when
        // the effective-path facts are present (Whisper; Parakeet omits all).
        streamingRequested: m.streamingEffective != nil ? m.streamingMode : nil,
        streamingEffective: m.streamingEffective,
        streamingDegradeReason: m.streamingDegradeReason,
        streamingFinalPath: m.streamingFinalPath,
        streamingDecodeCount: m.streamingDecodeCount,
        whisperSilentTailDropped: m.whisperSilentTailDropped,
        streamingCoveredSec: m.streamingCoveredSec,
        tailDecodeSec: m.tailDecodeSec,
        maxUnconfirmedWindowSec: m.maxUnconfirmedWindowSec,
        stopWhileDecodeInFlight: m.stopWhileDecodeInFlight)
    }
    let pasteFold: (latencyMs: Int, insertion: PasteInsertionTelemetry)? = m.flatMap { m in
      guard m.pasteTier != nil, let ms = m.pasteLatencyMs else { return nil }
      return (
        ms,
        PasteInsertionTelemetry(
          smartInsertionEnabled: m.smartInsertionEnabled,
          caretContextOutcome: m.caretContextOutcome,
          caretCaptureRetried: m.caretCaptureRetried,
          caretCaptureRetryMs: m.caretCaptureRetryMs,
          repairRules: m.repairRules,
          screenRead: m.screenRead,
          emailLayoutApplied: m.emailLayoutApplied,
          screenFileNames: m.screenFileNames,
          screenCodeNames: m.screenCodeNames,
          screenCodeNameCheck: m.screenCodeNameCheck,
          screenNames: m.screenNames,
          screenNameCheck: m.screenNameCheck,
          payloadKind: m.pastePayloadKind,
          axDeclineReason: m.axDeclineReason,
          axSettability: m.axSettability,
          languageResolutionSource: m.languageResolutionSource,
          languageConfidenceBucket: m.languageConfidenceBucket,
          casingDeadlinePhase: m.casingDeadlinePhase,
          casingLanguageMs: m.casingLanguageMs,
          casingOracleFetchMs: m.casingOracleFetchMs,
          casingRepairMs: m.casingRepairMs,
          casingOracleClosure: m.casingOracleClosure,
          casingOracleInflightMs: m.casingOracleInflightMs,
          casingOracleClosuresCompleted: m.casingOracleClosuresCompleted,
          casingOracleClosureMaxMs: m.casingOracleClosureMaxMs)
      )
    }
    dictationCompleted(
      result: "success",
      inputMode: inputMode,
      asrBackend: t.backendType.rawValue,
      model: model,
      llmProvider: t.llmProvider,
      fillerRemoval: false,
      targetApp: m?.targetApp,
      pasteResult: m?.pasteTier,
      deliveryOutcome: m?.deliveryOutcome,
      pasteCGEventFailure: m?.pasteCGEventFailure,
      pasteModifierClear: m?.pasteModifierClear,
      pasteKeyWait: m?.pasteKeyWait,
      pasteKeyWaitMs: m?.pasteKeyWaitMs,
      focusOwnerState: m?.focusOwnerState,
      e2eSeconds: m?.e2eSeconds ?? t.processingTime,
      asrSeconds: m?.asrLatencySeconds,
      llmSeconds: m?.llmLatencySeconds,
      itnRan: m?.itnRan,
      itnChanged: m?.itnChanged,
      itnFloorDelivered: m?.itnFloorDelivered,
      itnSkipReason: m?.itnSkipReason,
      itnLatencyMs: m?.itnLatencyMs,
      itnLenBefore: m?.itnLenBefore,
      itnLenAfter: m?.itnLenAfter,
      punctuationStatus: m?.punctuationStatus,
      punctuationRulesFired: m?.punctuationRulesFired,
      punctuationLanguage: m?.punctuationLanguage,
      punctuationResolutionSource: m?.punctuationResolutionSource,
      cleanupLanguage: m?.cleanupLanguage,
      cleanupLanguageSource: m?.cleanupLanguageSource,
      cleanupLanguageBucket: m?.cleanupLanguageBucket,
      emojiInInput: m?.emojiInInput,
      emojiDropped: m?.emojiDropped,
      emojiRestored: m?.emojiRestored,
      emojiRestoreIncomplete: m?.emojiRestoreIncomplete,
      emojiLatencyMs: m?.emojiLatencyMs,
      englishSpelling: m?.englishSpelling?.rawValue,
      spellingSwaps: m?.spellingSwaps,
      recordingSeconds: recordingSeconds,
      stopReason: stopReason,
      historySaveStatus: historySaveStatus,
      historySaveErrorClass: historySaveErrorClass,
      historyCommitQueueMs: historyCommitQueueMs,
      historyCommitMs: historyCommitMs,
      selectedTransport: selectedTransport,
      effectiveTransport: effectiveTransport,
      routeReason: routeReason,
      routeFallbackReason: routeFallbackReason,
      inputSelectionMode: inputSelectionMode,
      outputTransport: outputTransport,
      routeResolutionSource: routeResolutionSource,
      inputResolutionSource: inputResolutionSource,
      captureNativeRateHz: captureNativeRateHz,
      captureRingDropCount: captureRingDropCount,
      captureConverterErrorCount: captureConverterErrorCount,
      captureZeroOutputCount: captureZeroOutputCount,
      captureRateDivergenceDetected: captureRateDivergenceDetected,
      captureFormatStabilized: captureFormatStabilized,
      captureRebuiltForFormat: captureRebuiltForFormat,
      captureNativeChannelCount: captureNativeChannelCount,
      captureInputChannel: captureInputChannel,
      salvagedLeadTrimMs: salvagedLeadTrimMs,
      interruptedBy: interruptedBy,
      asrSalvageOutcome: asrSalvageOutcome,
      asrRetryOutcome: asrRetryOutcome,
      asr: asrFold,
      pasteLatencyMs: pasteFold?.latencyMs,
      pasteInsertion: pasteFold?.insertion ?? .init(),
      takeID: takeID,
      polishIntent: polishIntent,
      speechModel: speechModel,
      asrIncomplete: asrIncomplete
    )
    if let llmLat = m?.llmLatencySeconds, llmLat > 0, t.llmProvider != nil {
      llmPolishCompleted(
        provider: t.llmProvider ?? "unknown", model: t.llmModel,
        result: t.polishedText != nil ? "success" : "skipped", latencySeconds: llmLat,
        filterTripped: m?.polishFilterTripped,
        fellBackToRaw: m?.polishFellBackToRaw,
        fallbackReason: m?.polishFallbackReason,
        ollamaRemote: m?.polishRanRemote,
        modelSize: m?.polishModelSize,
        // #4473: an engine report belongs to an answer that was delivered.
        localDecode: t.polishedText != nil ? m?.polishLocalDecode : nil,
        // #5393: like the engine report, it belongs to a delivered answer.
        fastPolish: t.polishedText != nil ? m?.polishFastOutcome?.rawValue : nil,
        openAIAuth: t.polishedText != nil ? m?.polishOpenAIAuth?.rawValue : nil,
        validatorGuard: m?.polishValidatorGuard,
        symbolTokens: m?.symbolTokens,
        takeID: takeID,
        // #3195: only on an accepted Apple polish with a take; `result="skipped"`
        // rows never carry it.
        afmPrewarm: t.polishedText != nil && takeID != nil && t.llmProvider == "appleIntelligence"
          ? afmPrewarm : nil
      )
    }
  }

  // MARK: - App Lifecycle

  // MARK: - Escape Recovery (#2087)
  //
  // Take-keyed, content-free events. They exist because
  // `dictation.canceled` deliberately keeps its current meaning and emission
  // point: redefining a long-running production series from "requested" to
  // "actually discarded" would silently rewrite externally saved PostHog
  // insights and subscriptions, which no repo-side audit can clear. So this
  // feature is observed by its own events instead.
  //
  // NOTHING BUT LABELS, IDS AND DURATIONS. Never transcript text, clipboard
  // contents, target application name or bundle id, window title, accessibility
  // label, or anything derived from an `AXUIElement`. The privacy boundary is
  // the network: what reaches Envious Labs describes shape, never content.
  //
  // `take_id` is an ephemeral per-take correlation id, not the transcript row
  // id. `restored`, `kept` and `expired` can fire hours later and after a
  // relaunch, so the originating take id is persisted on the pending row and
  // read back — without that the funnel breaks at exactly the point it measures.

  /// An eligible cancel selected Escape Recovery.
  public func escapeRecoveryStarted(
    asrBackend: String, polishProvider: String, recordingDurationMs: Int, takeID: String,
    model: ASRModelAttribution?
  ) {
    var props: [String: Any] = [
      "asr_backend": asrBackend,
      "polish_provider": polishProvider,
      "recording_duration_ms": recordingDurationMs,
      "take_id": takeID,
    ]
    props.addModelAttribution(model)
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "escape_recovery.started",
          stringProps: [
            "asr_backend": asrBackend, "polish_provider": polishProvider, "take_id": takeID,
          ],
          intProps: ["recording_duration_ms": recordingDurationMs]
        ).withModelProperties(props))
    #endif
    postHogLane.capture("escape_recovery.started", properties: props)
  }

  /// #1946 chunk 2. One Phase-2 retry-decode attempt, started.
  ///
  /// The founder deferred moving the three remaining main-actor deadline call
  /// sites until this path is measured, so this pair of events is a CONDITION
  /// of that decision rather than an optional extra. Emitted at the attempt so
  /// unresolved starts are `started` minus `resolved`, rather than a number
  /// inferred from the resolutions that did arrive.
  ///
  /// Shape only, never content: no transcript, no audio, no sample values.
  public func asrRetryDeadlineStarted(
    takeID: String, asrBackend: String, budgetMs: Int, model: ASRModelAttribution?
  ) {
    var props: [String: Any] = [
      "phase": "started",
      "take_id": takeID,
      "asr_backend": asrBackend,
      "budget_ms": budgetMs,
    ]
    props.addModelAttribution(model)
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "asr.retry_deadline_observed",
          stringProps: ["phase": "started", "take_id": takeID, "asr_backend": asrBackend],
          intProps: ["budget_ms": budgetMs]
        ).withModelProperties(props))
    #endif
    postHogLane.capture("asr.retry_deadline_observed", properties: props)
  }

  /// The resolved half of `asrRetryDeadlineStarted`.
  ///
  /// Takes the ENUMS, not their raw values, for the same reason
  /// `escapeRecoveryCompleted` does: an invalid label must be unrepresentable.
  ///
  /// `operationReturnMs` is elapsed time from the wrapper's ENTRY to the decode
  /// returning. It is SAMPLED when the caller resumes, so on a timeout it can
  /// still carry a return that happened after the timer had already won; it is
  /// absent only when no return was recorded before that sample. Read it with
  /// `resolution`, never alone. `callerResumeMs` is entry to the main-actor
  /// caller continuing. The two are reported separately because a late CALLER
  /// resume means a blocked main actor, not a late decode, and only a late
  /// DECODE is evidence about the cutoff.
  ///
  /// `acceptedAfterCutoff` is the load-bearing field: a decode that returned
  /// past its own budget AND was accepted as this take's result. It ESTIMATES
  /// exposure to a stricter cutoff. It is not a claim about what a different
  /// scheduler would have done, and must not be read or labelled as "the timer
  /// would have fired".
  public func asrRetryDeadlineResolved(
    takeID: String,
    asrBackend: String,
    budgetMs: Int,
    resolution: ASRRetryDeadlineResolution,
    disposition: ASRRetryDeadlineDisposition,
    operationReturnMs: Int?,
    callerResumeMs: Int,
    acceptedAfterCutoff: Bool,
    model: ASRModelAttribution?
  ) {
    var props: [String: Any] = [
      "phase": "resolved",
      "take_id": takeID,
      "asr_backend": asrBackend,
      "budget_ms": budgetMs,
      "resolution": resolution.rawValue,
      "disposition": disposition.rawValue,
      "caller_resume_ms": callerResumeMs,
      "accepted_after_cutoff": acceptedAfterCutoff,
    ]
    // Absent rather than a sentinel. A negative or zero stand-in would be
    // indistinguishable from a real fast return once it reaches a chart.
    if let operationReturnMs { props["operation_return_ms"] = operationReturnMs }
    props.addModelAttribution(model)
    #if DEBUG
      var intProps: [String: Int] = ["budget_ms": budgetMs, "caller_resume_ms": callerResumeMs]
      if let operationReturnMs { intProps["operation_return_ms"] = operationReturnMs }
      testEventHook?(
        CapturedTelemetryEvent(
          name: "asr.retry_deadline_observed",
          stringProps: [
            "phase": "resolved", "take_id": takeID, "asr_backend": asrBackend,
            "resolution": resolution.rawValue, "disposition": disposition.rawValue,
          ],
          intProps: intProps,
          boolProps: ["accepted_after_cutoff": acceptedAfterCutoff]
        ).withModelProperties(props))
    #endif
    postHogLane.capture("asr.retry_deadline_observed", properties: props)
  }

  /// The attempt reached a terminal outcome.
  ///
  /// Takes the ENUM, not its raw value: an invalid label must be unrepresentable
  /// rather than merely discouraged. The set includes `abandoned` and
  /// `transcriptionFailed`, the two the abandonment contract creates.
  /// `durationMs` and `asrBackend` are OPTIONAL, and omitted rather than
  /// defaulted when the terminal produced no row to read them from. The
  /// terminals with no row — `abandoned`, `empty`, `transcriptionFailed` — are
  /// precisely the ones this funnel exists to count, so a default would put a
  /// fabricated backend and a zero duration on every failure and nowhere else,
  /// which is worse than a gap because it looks like data. Same contract the
  /// language fields keep (`KernelFinalizationWiring`): absent means no
  /// measurement was attempted, a value means one was taken. `escape_recovery.started`
  /// already carries the backend and the spoken length for every attempt under
  /// the same `take_id`, so the join, not a guess, is where those come from.
  public func escapeRecoveryCompleted(
    outcome: EscapeRecoveryTerminalOutcome, asrDurationMs: Int?, polishDurationMs: Int?,
    durationMs: Int?, asrBackend: String?, takeID: String, model: ASRModelAttribution?
  ) {
    var props: [String: Any] = [
      "outcome": outcome.rawValue,
      "take_id": takeID,
    ]
    // #3546: absent when the recovery's model is unknown, never defaulted.
    props.addModelAttribution(model)
    if let durationMs {
      props["duration_ms"] = durationMs
      // Seconds in the reserved aggregation slot, raw milliseconds under their
      // own name (#2060). `$value` is a mirror, never the only copy.
      props["$value"] = Double(durationMs) / 1000.0
    }
    if let asrBackend { props["asr_backend"] = asrBackend }
    if let asrDurationMs { props["asr_duration_ms"] = asrDurationMs }
    if let polishDurationMs { props["polish_duration_ms"] = polishDurationMs }
    #if DEBUG
      var intProps: [String: Int] = [:]
      if let durationMs { intProps["duration_ms"] = durationMs }
      if let asrDurationMs { intProps["asr_duration_ms"] = asrDurationMs }
      if let polishDurationMs { intProps["polish_duration_ms"] = polishDurationMs }
      var stringProps: [String: String] = [
        "outcome": outcome.rawValue, "take_id": takeID,
      ]
      if let asrBackend { stringProps["asr_backend"] = asrBackend }
      testEventHook?(
        CapturedTelemetryEvent(
          name: "escape_recovery.completed",
          stringProps: stringProps,
          intProps: intProps,
          doubleProps: durationMs.map { ["$value": Double($0) / 1000.0] } ?? [:]
        ).withModelProperties(props))
    #endif
    postHogLane.capture("escape_recovery.completed", properties: props)
  }

  /// The user got the text back.
  public func escapeRecoveryRestored(
    source: EscapeRecoveryRestoreSource, ageMs: Int,
    pasteResult: EscapeRecoveryPasteResult, takeID: String
  ) {
    let props: [String: Any] = [
      "source": source.rawValue,
      "age_ms": ageMs,
      "paste_result": pasteResult.rawValue,
      "take_id": takeID,
    ]
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "escape_recovery.restored",
          stringProps: [
            "source": source.rawValue, "paste_result": pasteResult.rawValue,
            "take_id": takeID,
          ],
          intProps: ["age_ms": ageMs]))
    #endif
    postHogLane.capture("escape_recovery.restored", properties: props)
  }

  /// Keep was pressed in History.
  public func escapeRecoveryKept(ageMs: Int, takeID: String) {
    let props: [String: Any] = ["age_ms": ageMs, "take_id": takeID]
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "escape_recovery.kept",
          stringProps: ["take_id": takeID],
          intProps: ["age_ms": ageMs]))
    #endif
    postHogLane.capture("escape_recovery.kept", properties: props)
  }

  /// A pending row aged out un-restored.
  ///
  /// The ratio of this to `restored` is the honest verdict on whether the
  /// feature earns its blast radius: output that is almost always ignored is a
  /// reason to remove it, and this is the instrument that would say so.
  public func escapeRecoveryExpired(ageMs: Int, takeID: String) {
    let props: [String: Any] = ["age_ms": ageMs, "take_id": takeID]
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "escape_recovery.expired",
          stringProps: ["take_id": takeID],
          intProps: ["age_ms": ageMs]))
    #endif
    postHogLane.capture("escape_recovery.expired", properties: props)
  }

  public func appLaunched(
    version: String, build: String, osVersion: String, hardware: String,
    deviceModel: String, isFreshInstall: Bool,
    aiCapable: Bool, aiEnabled: Bool, speechModelsInstalled: String? = nil
  ) {
    postHogLane.capture(
      "app.launched",
      properties: Self.appLaunchedProperties(
        version: version, build: build, osVersion: osVersion, hardware: hardware,
        deviceModel: deviceModel, isFreshInstall: isFreshInstall, aiCapable: aiCapable,
        aiEnabled: aiEnabled, speechModelsInstalled: speechModelsInstalled,
        physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory))
  }

  /// The `app.launched` row. #4578: `speech_models_installed` (`parakeet`, `whisper`, `both`,
  /// `none`) is absent when the installation reads did not settle; it does not tell a removed
  /// model from one never installed.
  ///
  /// #5375: `memory_gb` is the Mac's installed memory in whole GB (bytes / 2^30, rounded, the
  /// figure the EG-1 size cards show), so EG-1 size use can be read by memory. Absent when the
  /// read returns 0, never a made-up value. Once per launch on this existing row: no sampling.
  nonisolated static func appLaunchedProperties(
    version: String, build: String, osVersion: String, hardware: String,
    deviceModel: String, isFreshInstall: Bool, aiCapable: Bool, aiEnabled: Bool,
    speechModelsInstalled: String?, physicalMemoryBytes: UInt64
  ) -> [String: Any] {
    var properties: [String: Any] = [
      "version": version,
      "build": build,
      "os_version": osVersion,
      "hardware": hardware,
      // #1572: the SPECIFIC machine, alongside the architecture. `hardware` keeps
      // its meaning so its own history stays readable.
      "device_model": deviceModel,
      "is_fresh_install": isFreshInstall,
      "ai_capable": aiCapable,
      "ai_enabled": aiEnabled,
    ]
    if let speechModelsInstalled { properties["speech_models_installed"] = speechModelsInstalled }
    if physicalMemoryBytes > 0 {
      properties["memory_gb"] = Int((Double(physicalMemoryBytes) / 1_073_741_824).rounded())
    }
    return properties
  }

  /// #4021: a Core Audio device read on the off-main lane got no answer in time
  /// (`timed_out`), or such a read finally returned (`recovered`). #4601: also a job on the
  /// audio-unit lane (microphone start, release or check) that passed its own operation limit,
  /// once per such job; starts refused while it is stuck send nothing here. Shape only: which read, which
  /// phase, the bound that read was given and, on recovery, how long it took. No device names,
  /// UIDs or other content. `rare_failure`: zero rows on a healthy Mac; at most one `timed_out`
  /// and one `recovered` per abandoned read, because the lane refuses new reads while one is stuck.
  package func coreAudioReadStuck(
    read: CoreAudioReadTelemetry.Read, phase: CoreAudioReadTelemetry.Phase, boundMs: Int,
    returnedAfterMs: Int? = nil, releaseStep: CoreAudioReadTelemetry.ReleaseStep? = nil,
    refusedWhileStuck: Int? = nil,
    stopOSStatus: Int? = nil,
    uninitializeOSStatus: Int? = nil,
    disposeOSStatus: Int? = nil,
    skippedDispose: Bool? = nil,
    openOutcome: CoreAudioReadTelemetry.OpenOutcome? = nil,
    openStep: CoreAudioReadTelemetry.OpenStep? = nil,
    openOSStatus: Int? = nil
  ) {
    var props: [String: Any] = [
      "read": read.rawValue,
      "phase": phase.rawValue,
      "bound_ms": boundMs,
    ]
    // Only a recovery carries how long the read took.
    if phase == .recovered, let returnedAfterMs { props["returned_after_ms"] = returnedAfterMs }
    // #4934: the release step sampled when the limit passed, and (recovery only) how many reads
    // and opens were refused while it stayed stuck, plus native status / open-result diagnostics.
    if let releaseStep { props["release_step"] = releaseStep.rawValue }
    if phase == .recovered {
      if let refusedWhileStuck { props["refused_while_stuck"] = refusedWhileStuck }
      if let stopOSStatus { props["stop_os_status"] = stopOSStatus }
      if let uninitializeOSStatus { props["uninitialize_os_status"] = uninitializeOSStatus }
      if let disposeOSStatus { props["dispose_os_status"] = disposeOSStatus }
      if skippedDispose == true { props["skipped_dispose"] = true }
      if let openOutcome { props["open_outcome"] = openOutcome.rawValue }
      if let openStep { props["open_step"] = openStep.rawValue }
      if let openOSStatus { props["open_os_status"] = openOSStatus }
    }
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "audio.core_audio_read_stuck",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: props.compactMapValues { $0 as? Int },
          boolProps: props.compactMapValues { $0 as? Bool }))
      testRawPropertiesHook?("audio.core_audio_read_stuck", props)
    #endif
    SentryBreadcrumb.add(stage: "core_audio_lane", message: "read_stuck", data: props)
    postHogLane.capture("audio.core_audio_read_stuck", properties: props)
  }

  /// #3289: one sample per launch after 12 idle minutes: does an idle app give its memory back?
  /// Numbers and booleans only. `footprint_mb` is this process's `phys_footprint` in MiB and does
  /// not include the EG-1/S1-mini `llama-server` child process. Launch-scoped: no join key.
  ///
  /// `word_check_loaded`: the dictionary model (#5673) is in memory. `word_check_wanted`: a switch
  /// uses it (learning, or fixing learned words). Releases with the downloaded word check report that
  /// model in both.
  ///
  /// #3546 §3.7 T1: `model` is the speech model loaded at that moment (`loaded: true`), or nil
  /// (keys omitted) when none is loaded.
  public func appIdleMemory(
    footprintMB: Int, minutesSinceLaunch: Int, wordCheckLoaded: Bool, wordCheckWanted: Bool,
    model: ASRModelAttribution?
  ) {
    var props: [String: Any] = [
      "footprint_mb": footprintMB,
      "minutes_since_launch": minutesSinceLaunch,
      "word_check_loaded": wordCheckLoaded,
      "word_check_wanted": wordCheckWanted,
    ]
    props.addModelAttribution(model)
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "app.idle_memory",
          intProps: props.compactMapValues { $0 as? Int },
          boolProps: props.compactMapValues { $0 as? Bool }
        ).withModelProperties(props))
    #endif
    postHogLane.capture("app.idle_memory", properties: props)
  }

  public func providerChanged(from: String, to: String) {
    postHogLane.capture(
      "provider.changed",
      properties: [
        "from": from,
        "to": to,
      ])
  }

  // MARK: - Onboarding

  public func onboardingStarted() {
    postHogLane.capture("onboarding.started")
  }

  public func onboardingStepCompleted(
    step: String, result: String, durationSeconds: Double? = nil, polishRan: Bool? = nil
  )
  {
    var props: [String: Any] = ["step": step, "result": result]
    if let polishRan { props["polish_ran"] = polishRan }
    if let d = durationSeconds {
      // #2980: Double, the same type as `$value`. This and the fifteen other
      // numbers below travelled as `String(format:)`, which typed each PostHog
      // property as String on first sight (no numeric aggregation in the insight
      // builder, `toFloat` in every reader). Split any trend on the raw property
      // at the first release carrying this change.
      props["duration_seconds"] = d
      props["$value"] = d
    }
    #if DEBUG
      // #1176: mirror so the E2 `duration_seconds` plumbing is unit-verifiable;
      // #1846: derived from the emitted payload, never a parallel dictionary.
      testEventHook?(
        CapturedTelemetryEvent(
          name: "onboarding.step_completed",
          stringProps: props.compactMapValues { $0 as? String },
          doubleProps: props.compactMapValues { $0 as? Double },
          boolProps: polishRan.map { ["polish_ran": $0] } ?? [:]))
    #endif
    postHogLane.capture("onboarding.step_completed", properties: props)
  }

  /// `asr_backend` and `recording_mode` are the original contract (the daily report reads the
  /// event); #4528 §3.8 adds the Setup summary fields, all optional so existing callers and
  /// payloads are unchanged.
  public func onboardingCompleted(
    asrBackend: String, recordingMode: String, summary: OnboardingTelemetry.CompletionSummary? = nil
  ) {
    var props: [String: Any] = ["asr_backend": asrBackend, "recording_mode": recordingMode]
    if let summary {
      props["polish_provider"] = summary.polishProvider.rawValue
      props["polish_model_id"] = summary.polishModel.id
      props["speech_model_id"] = summary.speechModel.rawValue
      if let followed = summary.followedAllRecommendations {
        props["followed_all_recommendations"] = followed
      }
      // Mode only, like settings telemetry (`SettingsProjection.languageModeLabel`); the code is on
      // the language `choice_made` row.
      switch summary.languageMode {
      case .auto: props["language_mode"] = "auto"
      case .locked: props["language_mode"] = "locked"
      }
      props["rules_version"] = OnboardingTelemetry.boundedIdentifier(summary.rulesVersion)
      // The film may not have been shown (Skip practice ends Setup before it); only this
      // summary can say so, never `onboarding.film_finished`.
      props["film_result"] = summary.filmResult?.rawValue ?? "not_shown"
      if let deferred = summary.polishDeferred { props["polish_deferred"] = deferred }
      if let skipAhead = summary.skipAhead {
        props.merge(skipAhead.properties) { current, _ in current }
      }
    }
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "onboarding.completed",
          stringProps: props.compactMapValues { $0 as? String },
          boolProps: props.compactMapValues { $0 as? Bool }))
    #endif
    postHogLane.capture("onboarding.completed", properties: props)
  }

  /// #4528 §3.8: one row per Setup screen shown (at most 14 per visit; the coordinator dedupes,
  /// chunk F2). `elapsed_seconds` is time since the visit began; `$value` carries it.
  public func onboardingScreenViewed(
    step: String, entry: OnboardingTelemetry.Entry, elapsedSeconds: Double
  ) {
    let props: [String: Any] = [
      "step": OnboardingTelemetry.boundedIdentifier(step), "entry": entry.rawValue,
      "elapsed_seconds": elapsedSeconds, "$value": elapsedSeconds,
    ]
    captureMirrored("onboarding.screen_viewed", props)
  }

  /// #4528 §3.8: one row per final choice of each kind per visit (F2 aggregates). The value is
  /// typed per kind (`OnboardingTelemetry.Choice`), so only closed values can be sent: engines and
  /// providers are enums, polish picks and languages must be ones the app offers, a key is a
  /// closed outcome, and a cloud model must already be the settings-telemetry projection.
  public func onboardingChoiceMade(
    _ choice: OnboardingTelemetry.Choice, recommended: OnboardingTelemetry.Choice?,
    followedRecommendation: Bool?, rulesVersion: String
  ) {
    var props: [String: Any] = [
      "kind": choice.kind.rawValue, "value": choice.value,
      "rules_version": OnboardingTelemetry.boundedIdentifier(rulesVersion),
    ]
    // Unknown agreement (no recommendation for this kind) is omitted, never reported as false.
    if let followedRecommendation { props["followed_recommendation"] = followedRecommendation }
    if let recommended, recommended.kind == choice.kind { props["recommended_value"] = recommended.value }
    captureMirrored("onboarding.choice_made", props)
  }

  /// #4528 §3.8: one row per Setup download that ends (ok, failed or cancelled). `seconds` is
  /// the attempt's duration (`$value`); size is a coarse bucket, never exact bytes.
  public func onboardingDownloadFinished(
    model: OnboardingTelemetry.DownloadModel, result: OnboardingTelemetry.DownloadResult,
    seconds: Double, bytes: Int64?
  ) {
    let props: [String: Any] = [
      "model_kind": model.kind.rawValue, "model_id": model.id,
      "result": result.rawValue, "seconds": seconds, "$value": seconds,
      "bytes_bucket": OnboardingTelemetry.bytesBucket(bytes),
    ]
    captureMirrored("onboarding.download_finished", props)
  }

  /// #4845: Getting ready's Skip ahead offer, at most one `offered`, one `kept_waiting` and one
  /// of `skipped`/`download_won` per Setup visit (the coordinator latches). `waited_seconds` is the
  /// time since the visit first reached Getting ready (`$value`); the estimate is a coarse bucket.
  public func onboardingSkipAhead(
    action: OnboardingTelemetry.SkipAheadAction, polishModel: String, secondsLeft: Double?,
    waitedSeconds: Double, visit: String
  ) {
    let props: [String: Any] = [
      "action": action.rawValue,
      "setup_visit_id": OnboardingTelemetry.boundedIdentifier(visit),
      "polish_model": OnboardingTelemetry.polishValue(polishModel),
      "seconds_left_bucket": OnboardingTelemetry.secondsLeftBucket(secondsLeft),
      "waited_seconds": waitedSeconds, "$value": waitedSeconds,
    ]
    captureMirrored("onboarding.skip_ahead", props)
  }

  /// #4528 §3.8: once per visit when the refresher film ends.
  public func onboardingFilmFinished(result: OnboardingTelemetry.FilmResult, lastScene: String) {
    let props: [String: Any] = [
      "result": result.rawValue, "last_scene": OnboardingTelemetry.boundedIdentifier(lastScene),
    ]
    captureMirrored("onboarding.film_finished", props)
  }

  /// One capture path for the #4528 onboarding and #5394 ChatGPT events: the SDK's consent and volume policy apply
  /// as for every event; the DEBUG mirror is derived from the emitted payload.
  private func captureMirrored(_ name: String, _ props: [String: Any]) {
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: name,
          stringProps: props.compactMapValues { $0 as? String },
          doubleProps: props.compactMapValues { $0 as? Double },
          boolProps: props.compactMapValues { $0 as? Bool }))
    #endif
    postHogLane.capture(name, properties: props)
  }

  /// Telemetry Bible Phase 7 (#1176): a first-run user was blocked on a setup
  /// step (model-warmup failure or mic-permission denial). `permission` is absent
  /// for non-permission steps. `durationSeconds` = time on this step before the
  /// block. Lets us see WHICH step / permission stalls onboarding.
  public func onboardingStepBlocked(
    step: String, reason: String, permission: String? = nil, durationSeconds: Double? = nil
  ) {
    var props: [String: Any] = ["step": step, "reason": reason]
    if let permission { props["permission"] = permission }
    if let d = durationSeconds {
      props["duration_seconds"] = d  // #2980: Double
      props["$value"] = d  // raw numeric for PostHog aggregation (matches step_completed)
    }
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "onboarding.step_blocked",
          stringProps: props.compactMapValues { $0 as? String },
          doubleProps: props.compactMapValues { $0 as? Double }))
    #endif
    postHogLane.capture("onboarding.step_blocked", properties: props)
  }

  /// Telemetry Bible Phase 7 (#1176): a first-run user left setup incomplete via
  /// window-close (`abandonReason=window_closed`) or app-quit (`app_quit`). Fired
  /// exactly once per presentation (deduped by `OnboardingProgress.terminalEmitted`).
  /// `elapsedSeconds` = total since the session began (distinct from a step's
  /// `duration_seconds`). Carries the permission posture so an AX-blocked drop is
  /// visible. `app_quit` is best-effort (a `kill -9` bypasses `applicationWillTerminate`).
  public func onboardingAbandoned(
    screen: String, step: String, elapsedSeconds: Double?,
    micStatus: String, accessibilityStatus: String, abandonReason: String, source: String,
    skipAhead: OnboardingTelemetry.SkipAheadVisitSummary? = nil
  ) {
    var props: [String: Any] = [
      "screen": screen, "step": step, "mic_status": micStatus,
      "accessibility_status": accessibilityStatus, "abandon_reason": abandonReason,
      "source": source,
    ]
    if let skipAhead { props.merge(skipAhead.properties) { current, _ in current } }
    if let e = elapsedSeconds {
      props["elapsed_seconds"] = e  // #2980: Double
      props["$value"] = e  // raw numeric for PostHog aggregation (matches step_completed)
    }
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "onboarding.abandoned",
          stringProps: props.compactMapValues { $0 as? String },
          doubleProps: props.compactMapValues { $0 as? Double }))
    #endif
    postHogLane.capture("onboarding.abandoned", properties: props)
  }

  /// #4528 §3.8: the new Setup blockers (key check, disk, download), alongside the existing
  /// warm-up and permission reasons. Same event and properties as the string form.
  public func onboardingStepBlocked(
    step: String, reason: OnboardingTelemetry.BlockedReason, durationSeconds: Double? = nil
  ) {
    onboardingStepBlocked(step: step, reason: reason.rawValue, durationSeconds: durationSeconds)
  }

  // MARK: - Audio System Events (issue #574)

  /// Fired when an OS-level audio event (default-device change, capture-device
  /// connect/disconnect) is observed during an active recording. Lets us
  /// correlate route changes with active heart-path activity in PostHog so
  /// future V2 Lane A scenarios are designed against actual user behavior.
  ///
  /// Idle-time events fire only as Sentry breadcrumbs (no PostHog event) so
  /// we do not flood the dashboard with background route churn.
  public func audioSystemEventDuringRecording(
    event: String, backend: String, transport: String
  ) {
    postHogLane.capture(
      "audio.system_event_during_recording",
      properties: [
        "event": event,
        "backend": backend,
        "transport": transport,
      ])
  }

  // MARK: - Permissions

  /// #4532: `healID` is a random, content-free id for one Accessibility repair attempt, so the
  /// attempt's events (reset, restart, outcome) join across a relaunch. Omitted when nil.
  /// #4923: `resolvedAfterRelaunch` is the limited restart's permission outcome (full after the
  /// restart), sent only on that one event.
  public func permissionStatus(
    permission: String, status: String, context: String, healID: String? = nil,
    resolvedAfterRelaunch: Bool? = nil
  ) {
    var props: [String: String] = [
      "permission": permission,
      "status": status,
      "context": context,
    ]
    if let healID { props["heal_id"] = healID }
    var properties: [String: Any] = props
    var bools: [String: Bool] = [:]
    if let resolvedAfterRelaunch {
      bools["resolved_after_relaunch"] = resolvedAfterRelaunch
      properties["resolved_after_relaunch"] = resolvedAfterRelaunch
    }
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(name: "permission.status", stringProps: props, boolProps: bools))
    #endif
    postHogLane.capture("permission.status", properties: properties)
  }

  // MARK: - Dictation Lifecycle

  /// #1846: `takeID` names WHICH dictation this event belongs to, so an error in
  /// Sentry can be joined to this person's usage. Omitted when nil rather than sent
  /// as an empty string — a query must be able to tell "no take" from "a take
  /// whose id we lost", and a release predating this change omits it entirely.
  public func dictationInvoked(
    triggerSource: String, inputMode: String, targetApp: String?, takeID: String? = nil
  ) {
    var props: [String: Any] = ["trigger_source": triggerSource, "input_mode": inputMode]
    if let app = targetApp { props["target_app"] = app }
    if let takeID { props["take_id"] = takeID }
    #if DEBUG
      // DERIVED from `props`, not rebuilt beside it (#1846). A parallel dictionary
      // is a second implementation, so a test reading it proves nothing about what
      // PostHog receives: deleting the real `props["take_id"]` line above would
      // have left every wire-level test green. Every value on this event is a
      // String, so the projection is lossless here.
      let stringProps = props.compactMapValues { $0 as? String }
      testEventHook?(
        CapturedTelemetryEvent(name: "dictation.invoked", stringProps: stringProps))
    #endif
    postHogLane.capture("dictation.invoked", properties: props)
  }

  // MARK: - Hotkey / input (Telemetry Bible Phase 6, #1175)

  /// A hotkey registration FAILED (Carbon `RegisterEventHotKey` returned
  /// non-`noErr`, or the keyboard listener's event tap did not install). Emitted
  /// only on failure. `HotkeyTelemetrySink.live` pairs it with a Sentry handled
  /// error, or, for an event-tap failure without the Accessibility grant, with a
  /// Sentry breadcrumb (#3848); this is the PostHog breakdown by mechanism /
  /// kind / key shape. `osStatus` present only for the Carbon path. Metadata
  /// only — never the key codes.
  public func hotkeyRegistration(
    mechanism: String, hotkeyKind: String, osStatus: Int32?, keyShape: String
  ) {
    var props: [String: Any] = [
      "mechanism": mechanism, "hotkey_kind": hotkeyKind, "key_shape": keyShape,
    ]
    if let osStatus { props["os_status"] = Int(osStatus) }
    #if DEBUG
      var intProps: [String: Int] = [:]
      if let osStatus { intProps["os_status"] = Int(osStatus) }
      testEventHook?(
        CapturedTelemetryEvent(
          name: "hotkey.registration",
          stringProps: [
            "mechanism": mechanism, "hotkey_kind": hotkeyKind, "key_shape": keyShape,
          ],
          intProps: intProps))
    #endif
    postHogLane.capture("hotkey.registration", properties: props)
  }

  /// #3544 P3, P6: the keyboard listener had trouble (an installation ended after an OS disable,
  /// an install succeeded after failed attempts), recovered a stale key, or the Secure Input notice
  /// was shown. Counts and closed-set strings.
  public func hotkeyListenerHealth(_ report: HotkeyListenerHealthReport) {
    var props: [String: Any] = [
      "terminal": report.terminal, "reason": report.reason,
      "disable_episodes": report.disableEpisodes, "reenables": report.reenables,
      "install_attempts": report.installAttempts, "install_failures": report.installFailures,
      "installs": report.installs,
    ]
    if let staleKind = report.staleKind { props["stale_kind"] = staleKind }
    #if DEBUG
      // Derived from `props`, every typed bucket, as `hotkeyPressed` does.
      testEventHook?(
        CapturedTelemetryEvent(
          name: "hotkey.listener_health",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: props.compactMapValues { $0 as? Int },
          doubleProps: props.compactMapValues { $0 as? Double },
          boolProps: props.compactMapValues { $0 as? Bool }))
    #endif
    postHogLane.capture("hotkey.listener_health", properties: props)
  }

  /// A raw accepted hotkey keydown was routed to a recording action — the C3
  /// denominator for `dictation.invoked` (which fires post-commit and under-fires
  /// raw presses). Metadata only (low-cardinality enums; never the key codes).
  public func hotkeyPressed(
    triggerSource: String, inputMode: String, keyShape: String, keyIdentity: String,
    pressAction: String, windowTiming: String? = nil, recordRole: String? = nil
  ) {
    var props: [String: Any] = [
      "trigger_source": triggerSource, "input_mode": inputMode,
      "key_shape": keyShape, "key_identity": keyIdentity, "press_action": pressAction,
    ]
    // #3534: present only on hands-free lock intents (`rescued` / `on_time`) and on a press
    // that came before the lone-tap stop it lost to (`after_stop_timer`); absent otherwise.
    if let windowTiming { props["window_timing"] = windowTiming }
    // #5109: present on recording hotkey presses (`record` / `record_unpolished`); absent otherwise.
    if let recordRole { props["record_role"] = recordRole }
    #if DEBUG
      // #1987: DERIVED from `props`, never re-listed. The previous shape built the
      // test projection independently of the real payload, so a test could assert a
      // property the shipped event did not actually carry. A verifier that
      // re-implements its subject proves only that the copy works.
      //
      // Every typed bucket is projected, not just strings. Projecting only
      // `stringProps` makes an integer leak INVISIBLE to the privacy test: adding
      // `props["key_code"] = 63` would reach PostHog while the hook silently
      // dropped it, leaving a test named "no raw key code" green. The settings
      // snapshot already checked the union; this is its twin, fixed after the
      // integration audit found the class had been closed on one side only.
      testEventHook?(
        CapturedTelemetryEvent(
          name: "hotkey.pressed",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: props.compactMapValues { $0 as? Int },
          doubleProps: props.compactMapValues { $0 as? Double },
          boolProps: props.compactMapValues { $0 as? Bool }))
    #endif
    postHogLane.capture("hotkey.pressed", properties: props)
  }

  /// Quick Add opened (#2381). Shape only.
  ///
  /// **The selected word is NEVER a property here, and this is the event where it would be easiest
  /// to add.** `CLAUDE.md` puts the privacy boundary at the network and the test is whether USER
  /// CONTENT crosses it: `heard_length` is a scalar count, `top_score` is a number about a match, and
  /// the bundle id names an APP rather than anything the user wrote. The word itself never leaves the
  /// machine, and it is not in the local log either.
  ///
  /// `top_score` ships RAW rather than bucketed. It is a similarity between two strings, not a
  /// property of either; bucketing it would destroy the only signal that says whether the confidence
  /// bar is set right, which is the number this feature will actually be tuned on.
  ///
  /// **`acquired`, `acquisition_ms` and `clipboard_restore` are #2465's, and the first of them is
  /// the one that matters.** Without it nothing distinguishes an app whose selection we can read
  /// from one that only works because we briefly took the user's clipboard — the same funnel, the
  /// same success, two very different things to know about a bundle id. It is also the number that
  /// says how large the fallback class actually is. All three are shape: a path, a duration, and an
  /// outcome, none of them anything the user wrote.
  public func quickAddOpened(
    door: String, hadSelection: Bool, refuseReason: String?, candidateCount: Int,
    preselected: Bool, topScore: Double?, sourceBundleID: String?, heardLength: Int,
    acquired: String, acquisitionMilliseconds: Int?, clipboardRestore: String,
    modifierReleaseMilliseconds: Int?, bringBack: String?
  ) {
    var props: [String: Any] = [
      "door": door, "had_selection": hadSelection, "candidate_count": candidateCount,
      "preselected": preselected, "heard_length": heardLength,
      "refuse_reason": refuseReason ?? "none",
      "source_bundle_id": sourceBundleID ?? "unknown",
      "acquired": acquired,
      "clipboard_restore": clipboardRestore,
    ]
    // Absent rather than zero when no fallback ran: a zero would be a real measurement of something
    // that did not happen, and it would drag every average toward it.
    if let acquisitionMilliseconds { props["acquisition_ms"] = acquisitionMilliseconds }
    // #2481: how long the shortcut keys took to come up in the copy fallback's wait. Absent, not
    // zero, when no wait cleared; zero is a real reading (the keys were already up).
    if let modifierReleaseMilliseconds { props["modifier_release_ms"] = modifierReleaseMilliseconds }
    // #3986: what the copy fallback's bring-back step found (not_needed, front, timed_out,
    // target_gone). Absent when the ladder ended before that step.
    if let bringBack { props["bring_back"] = bringBack }
    if let topScore { props["top_score"] = (topScore * 100).rounded() / 100 }
    #if DEBUG
      // DERIVED from `props`, never re-listed — the #1987 lesson. A projection built independently
      // of the real payload lets a test assert a property the shipped event does not carry, and it
      // also hides a leak: an added non-String value would reach PostHog while a string-only hook
      // dropped it, leaving a privacy test green.
      testEventHook?(
        CapturedTelemetryEvent(
          name: "quick_add.opened",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: props.compactMapValues { $0 as? Int },
          doubleProps: props.compactMapValues { $0 as? Double },
          boolProps: props.compactMapValues { $0 as? Bool }))
    #endif
    postHogLane.capture("quick_add.opened", properties: props)
  }

  /// Paste or Copy Last Dictation was invoked (#3106). One row per deliberate invocation.
  ///
  /// Shape only: which action, from where, and what happened. Never the text, the row id, the take
  /// id or the target application. `outcome=dispatched` means Cmd+V was posted, not that it landed.
  /// Reader: the "Last dictation reuse" insight (analytics-operations.md FACT: app-posthog-events).
  public func lastDictationReused(action: String, source: String, outcome: String) {
    let props: [String: Any] = ["action": action, "source": source, "outcome": outcome]
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "dictation.last_reused",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: props.compactMapValues { $0 as? Int },
          doubleProps: props.compactMapValues { $0 as? Double },
          boolProps: props.compactMapValues { $0 as? Bool }))
    #endif
    postHogLane.capture("dictation.last_reused", properties: props)
  }

  /// An AI polish setup warning was shown or answered (#3438 M2). One row per showing (leave
  /// dialog, card) or per press (every surface). Menu and banner rows are presses only.
  ///
  /// Closed values only: the surface, the action, the setup problem tag and the provider's
  /// enum name. `take_id` only on card rows, to join the take that raised the card. Never a key,
  /// a model name, an error message or any text. Reader: the "Polish setup prompts" funnel by
  /// surface and action per day, checked in the post-release review.
  public func polishSetupPrompt(
    surface: String, action: String, problem: String, provider: String, takeID: String?,
    variant: String? = nil
  ) {
    var props: [String: Any] = [
      "surface": surface, "action": action, "problem": problem, "provider": provider,
    ]
    if let takeID { props["take_id"] = takeID }
    // #3988: which outside-stop notice the card was (`first` | `escalated`); setup prompts omit it.
    if let variant { props["variant"] = variant }
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "polish_setup.prompt",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: props.compactMapValues { $0 as? Int },
          doubleProps: props.compactMapValues { $0 as? Double },
          boolProps: props.compactMapValues { $0 as? Bool }))
    #endif
    postHogLane.capture("polish_setup.prompt", properties: props)
  }

  /// #5394: one row per "Continue with ChatGPT" that ended. `outcome` is how it ended, `kind` is
  /// `new` or `reauth`. Never an account, email, token or id.
  public func chatGPTSignInCompleted(outcome: String, kind: String, durationSeconds: Double) {
    captureMirrored(
      "chatgpt.sign_in_completed",
      ["outcome": outcome, "kind": kind, "duration_seconds": durationSeconds])
  }

  /// #5394: a ChatGPT session ended: by the person (`user`) or by OpenAI (`server`).
  /// `revocation` says whether OpenAI confirmed the person's sign-out.
  public func chatGPTSignedOut(cause: String, revocation: String) {
    captureMirrored("chatgpt.signed_out", ["cause": cause, "revocation": revocation])
  }

  /// A committed key paste's arrival session ended (#3106). One row per committed session.
  ///
  /// What the one shared reader observed in the destination field, never whether the paste
  /// succeeded: `found` is a new occurrence in the same field; `absent` and `no_target` are the
  /// only negatives, and each required an intact comparison; `cannot_read` and `inconclusive` are
  /// neither. `resolve_ms` is dispatch to the landing decision. `late_check_status` says whether a
  /// potential miss was watched afterwards (`not_applicable`, `completed_no_hit`, `found`,
  /// `censored`); `late_found_ms` (dispatch to the late sighting) is present only for `found`.
  /// Since #4426 the watch runs to 2,500 ms after dispatch (1,500 before), so `completed_no_hit`
  /// covers a longer horizon: compare it across that change only split by app version.
  /// `patience_ms` (#4426) is the effective scheduled patience frozen at commit, not measured
  /// verdict or notice latency: the learned estimate floored by the app's own deadline and capped
  /// at the 2,500 ms scheduled observation cap (300 to 2,500; 1,500 for an app not yet learned).
  /// Slow Accessibility reads or a busy main actor can run past it.
  /// Shape only: no text, selection, window title, bundle id or manual-accessibility flag.
  /// `take_id` is omitted, never invented, when the session carried none; the join's take-coverage
  /// query counts that row as a gap. Sampled by `TelemetryVolumePolicy` (an early `found` at the
  /// common rate, everything else whole). Reader: the "Paste landing" insight (the app PostHog
  /// events fact in the analytics operations knowledge).
  public func pasteLandingObserved(
    takeID: String?, tier: String, observed: String, reason: String, appClass: String,
    hostExposedFocus: Bool, targetWindow: String, beforeMs: Int, resolveMs: Int,
    lateCheckStatus: String, lateFoundMs: Int?, patienceMs: Int, origin: String? = nil
  ) {
    var props: [String: Any] = [
      "tier": tier, "observed": observed, "reason": reason, "app_class": appClass,
      "host_exposed_focus": hostExposedFocus, "target_window": targetWindow,
      "before_ms": beforeMs, "resolve_ms": resolveMs, "late_check_status": lateCheckStatus,
      "patience_ms": patienceMs,
    ]
    if let lateFoundMs { props["late_found_ms"] = lateFoundMs }
    if let takeID { props["take_id"] = takeID }
    // #3437: present only for an Escape Recovery Undo restore; a dictation row is unchanged.
    if let origin { props["origin"] = origin }
    #if DEBUG
      // The raw dictionary too: the typed projection below drops any value of another type, so an
      // exact-shape test reading only it could pass with an extra array on the wire.
      testRawPropertiesHook?("paste.landing_observed", props)
      testEventHook?(
        CapturedTelemetryEvent(
          name: "paste.landing_observed",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: props.compactMapValues { $0 as? Int },
          doubleProps: props.compactMapValues { $0 as? Double },
          boolProps: props.compactMapValues { $0 as? Bool }))
    #endif
    postHogLane.capture("paste.landing_observed", properties: props)
  }

  /// A checked miss kept the dictation on the clipboard, or yielded to the user's own copy (#3106
  /// PR B). At most one row per take, never sampled.
  ///
  /// `outcome`: `retained` (the board holds the take's text, verified) or `yielded` (the user or
  /// another writer took the board first; nothing was written). `pill_shown` is the overlay's own
  /// verdict for the "Copied. Press ⌘V to paste" notice, `false` for `yielded`. Shape only: no text,
  /// bundle id or window. Owner: `PasteCascadeExecutor.landingCheck`. Reader: the #3106 release
  /// review (the app PostHog events fact in the analytics operations knowledge).
  public func pasteLandingRetained(
    takeID: String?, tier: String, appClass: String, outcome: String, pillShown: Bool,
    origin: String? = nil
  ) {
    var props: [String: Any] = [
      "tier": tier, "app_class": appClass, "outcome": outcome, "pill_shown": pillShown,
    ]
    if let takeID { props["take_id"] = takeID }
    // #3437: present only for an Escape Recovery Undo restore; a dictation row is unchanged.
    if let origin { props["origin"] = origin }
    #if DEBUG
      testRawPropertiesHook?("paste.landing_retained", props)
      testEventHook?(
        CapturedTelemetryEvent(
          name: "paste.landing_retained",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: props.compactMapValues { $0 as? Int },
          doubleProps: props.compactMapValues { $0 as? Double },
          boolProps: props.compactMapValues { $0 as? Bool }))
    #endif
    postHogLane.capture("paste.landing_retained", properties: props)
  }

  /// Quick Add ended (#2381). Shape only; the same privacy boundary as `quick_add.opened`.
  ///
  /// `candidate_rank` is the POSITION the user accepted, which is what says whether the ranking is
  /// earning its place: rank 0 is the guess landing, anything else is the user correcting it.
  ///
  /// `save_kind` (#5075) is `self_learning` or `hard_swap`, sent only when the write stored a
  /// spelling and confirmed its kind; absent otherwise.
  public func quickAddResolved(
    outcome: String, usedSearch: Bool, candidateRank: Int?, targetKind: String?,
    elapsedMilliseconds: Int, saveKind: String?
  ) {
    var props: [String: Any] = [
      "outcome": outcome, "used_search": usedSearch, "elapsed_ms": elapsedMilliseconds,
      "target_kind": targetKind ?? "none",
    ]
    if let candidateRank { props["candidate_rank"] = candidateRank }
    if let saveKind { props["save_kind"] = saveKind }
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "quick_add.resolved",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: props.compactMapValues { $0 as? Int },
          doubleProps: props.compactMapValues { $0 as? Double },
          boolProps: props.compactMapValues { $0 as? Bool }))
    #endif
    postHogLane.capture("quick_add.resolved", properties: props)
  }

  /// #1631: a recorded hands-free intent reached a publication decision. Sibling
  /// of `hotkey.pressed`, NOT a replacement — `hotkey.pressed` keeps meaning "a
  /// press was received" and every one of its values is unchanged. This event
  /// carries the outcome that `hotkey.pressed` deliberately does not know.
  ///
  /// Emitted exactly once per recorded intent. A refusal landing before any
  /// intent was recorded produces no decision, so the absence of an event for a
  /// fast cold refusal is correct, not a gap.
  ///
  /// `reason=publication_unavailable` means a nil collaborator during app
  /// lifetime — a fault, kept distinct from `not_lockable_at_publication` so an
  /// ownership bug cannot hide inside a normal-looking refusal rate.
  public func hotkeyLockResolved(committed: Bool, reason: String) {
    let props: [String: Any] = ["committed": committed, "reason": reason]
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "hotkey.lock_resolved",
          stringProps: ["reason": reason],
          boolProps: ["committed": committed]))
    #endif
    postHogLane.capture("hotkey.lock_resolved", properties: props)
  }

  /// #3862: help callback observations, never a claim of visible text or a failure.
  /// Native hover tooltip visibility is outside this event's observation boundary.
  package func settingsHelpObserved(_ observation: SettingsHelpObservation) {
    guard settingsHelpCaptureBudget.admit(
      observation, captureAvailable: ObservabilityBootstrap.isUsageCaptureRunning
    ) else { return }
    let props = Self.settingsHelpProperties(
      observation, osVersion: ProcessInfo.processInfo.operatingSystemVersionString)
    #if DEBUG
      testEventHook?(CapturedTelemetryEvent(
        name: "settings.help_observed",
        stringProps: props.compactMapValues { $0 as? String },
        intProps: props.compactMapValues { $0 as? Int },
        doubleProps: props.compactMapValues { $0 as? Double },
        boolProps: props.compactMapValues { $0 as? Bool }))
      let line = "SETTINGS_HELP id=\(observation.interactionID.uuidString) interaction=\(observation.interaction.rawValue) phase=\(observation.phase.rawValue) sequence=\(observation.sequence) elapsed_ms=\(observation.elapsedMilliseconds) pointer_inside=\(observation.pointerInside) app_active=\(observation.appActive) has_key_window=\(observation.hasKeyWindow) escape_observed=\(observation.escapeObserved) os_version=\(ProcessInfo.processInfo.operatingSystemVersionString)"
      Task { await AppLogger.shared.log(line, category: "SettingsHelp") }
    #endif
    postHogLane.capture("settings.help_observed", properties: props)
  }

  /// Shared projection for the SDK boundary and its schema test. The live caller supplies OS metadata.
  static func settingsHelpProperties(
    _ observation: SettingsHelpObservation, osVersion: String
  ) -> [String: Any] {
    var props = observation.properties
    props["os_version"] = osVersion
    return props
  }

  /// #3482: one finished Settings search attempt (plan §8.1). Closed values and counts; the
  /// typed text only when the search found nothing or was bypassed with the sidebar, already
  /// passed through `SettingsSearchQueryFilter`. Never sent to Sentry or any log. The caller
  /// checks "Share usage metrics" at the terminal; PostHog itself runs only while it is on.
  public func settingsSearchFinished(_ finished: SettingsSearchFinished) {
    var strings: [String: String] = [
      "outcome": finished.outcome.rawValue, "ended_by": finished.endedBy.rawValue,
      "app_language": finished.appLanguage,
    ]
    if let page = finished.sidebarPage { strings["page"] = page }
    if let tab = finished.sidebarTab { strings["tab"] = tab }
    if let query = finished.query { strings["query"] = query }
    let ints: [String: Int] = ["result_count": finished.resultCount]
    var doubles: [String: Double] = [:]
    if let elapsed = finished.meaningElapsedMilliseconds { doubles["meaning_elapsed_ms"] = elapsed }
    var props: [String: Any] = [:]
    for (k, v) in strings { props[k] = v }
    for (k, v) in ints { props[k] = v }
    for (k, v) in doubles { props[k] = v }
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "settings.search_finished", stringProps: strings, intProps: ints,
          doubleProps: doubles, boolProps: [:]))
    #endif
    postHogLane.capture("settings.search_finished", properties: props)
  }

  /// #3292: one nonblocking handoff for production and isolated tests. The returned task is
  /// the subject-owned completion signal; delivery never waits for analytics.
  nonisolated static func enqueueFeedbackRefusal(
    _ observation: FeedbackRefusalObservation,
    service: @escaping @MainActor @Sendable () -> TelemetryService = { .shared }
  ) -> Task<Void, Never> {
    Task { @MainActor in service().feedbackReportRefused(observation) }
  }

  /// Received observations, not unique reports, persisted rejections or backlog. Usage capture
  /// must be running when this main-actor task executes. Nothing is replayed when metrics turns on.
  func feedbackReportRefused(_ observation: FeedbackRefusalObservation) {
    let captureRunning = feedbackRefusalCaptureAvailable()
    #if DEBUG
      let line = "feedback_refused kind=\(observation.kind.rawValue)"
        + " status=\(observation.httpStatus.map(String.init) ?? "none")"
        + " size=\(observation.reportSizeBucket.rawValue)"
        + " prior_retries=\(observation.priorRetryCount) capture=\(captureRunning)"
      Task { await AppLogger.shared.log(line, category: "Telemetry") }
    #endif
    guard captureRunning else { return }
    let strings = [
      "refusal_kind": observation.kind.rawValue,
      "report_size_bucket": observation.reportSizeBucket.rawValue,
    ]
    var ints = ["prior_retry_count": observation.priorRetryCount]
    if let status = observation.httpStatus { ints["http_status"] = status }
    var props: [String: Any] = [:]
    for (key, value) in strings { props[key] = value }
    for (key, value) in ints { props[key] = value }
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "feedback.report_refused", stringProps: strings, intProps: ints))
      testRawPropertiesHook?("feedback.report_refused", props)
    #endif
    if let feedbackRefusalCapture {
      feedbackRefusalCapture(props)
    } else {
      postHogLane.capture("feedback.report_refused", properties: props)
    }
  }

  /// #3275: how one in-app help check ended, once per check, from `FeedbackSubmission`. Counts,
  /// closed values and version stamps only: never the message, a concern, a quote, card text or a
  /// link (the message goes to TypeSafe for the check; none of it comes here). Fires only while
  /// PostHog runs, which the "Share usage metrics" switch controls; the feedback report and its
  /// Sentry tags do not depend on it. `$value` is the check's duration in seconds.
  public func helpCheckTerminal(_ terminal: HelpCheckTerminal) {
    var strings: [String: String] = [
      "outcome": terminal.outcome.rawValue, "mode": terminal.mode.rawValue,
      "duration_bucket": terminal.durationBucket, "os_version": Self.osVersionString,
      "device_model": Self.deviceModel,
    ]
    if let failure = terminal.failure { strings["failure"] = failure.rawValue }
    if let split = terminal.splitFailure { strings["split_failure"] = split.rawValue }
    if let v = terminal.versions {
      strings["kb_version"] = v.kb
      strings["jev_version"] = v.jevModel
      strings["decomposition_version"] = v.decomposition
      strings["decision_version"] = v.decision
      strings["threshold_version"] = v.threshold
    }
    let ints: [String: Int] = [
      "issue_count": terminal.issues, "card_count": terminal.cards,
      "section_count": terminal.sections, "page_count": terminal.pages,
      "solved_count": terminal.solved, "unmatched_count": terminal.unmatched,
    ]
    var bools: [String: Bool] = ["overflow": terminal.overflow]
    if let coverage = terminal.coveragePassed { bools["coverage_passed"] = coverage }
    var props: [String: Any] = ["$value": terminal.checkSeconds]
    for (k, v) in strings { props[k] = v }
    for (k, v) in ints { props[k] = v }
    for (k, v) in bools { props[k] = v }
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "feedback.help_check_terminal", stringProps: strings, intProps: ints,
          doubleProps: ["$value": terminal.checkSeconds], boolProps: bools))
    #endif
    postHogLane.capture("feedback.help_check_terminal", properties: props)
  }

  private static let osVersionString: String = {
    let os = ProcessInfo.processInfo.operatingSystemVersion
    return "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
  }()

  /// The Mac's model identifier (`Mac16,12`): hardware, not content.
  private static let deviceModel: String = {
    var size = 0
    guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return "unknown" }
    return String(cString: buffer)
  }()

  /// #1177 (Telemetry Bible Phase 8): a limb failed quietly — the user still got
  /// raw text or a small glitch, but until now we had zero signal. ONE event for
  /// every quiet-limb site (ASR streaming finalize, output-safety classifier
  /// prewarm, Ollama eviction, cloud pre-warm, legacy-key cleanup). Metadata only —
  /// never transcript/content/key material.
  ///
  /// #2060: `$value` carries the duration in SECONDS, the house unit for every
  /// duration-bearing emitter in this file. It used to carry raw milliseconds,
  /// which made any chart spanning this event and a seconds-based sibling wrong
  /// by 1000x. The raw millisecond value is unchanged and still queryable under
  /// `duration_ms`, so nothing is lost by the conversion.
  public func limbFailureObserved(
    limb: String, operation: String, result: String,
    errorCategory: String, durationMs: Int?
  ) {
    var props: [String: Any] = [
      "limb": limb, "operation": operation, "result": result,
      "error_category": errorCategory,
    ]
    if let durationMs {
      props["duration_ms"] = durationMs
      props["$value"] = Double(durationMs) / 1000.0
    }
    #if DEBUG
      var intProps: [String: Int] = [:]
      var doubleProps: [String: Double] = [:]
      if let durationMs {
        intProps["duration_ms"] = durationMs
        // #2060: the unit is the thing under test, so the seam must expose the
        // emitted `$value` itself rather than the input it was derived from.
        doubleProps["$value"] = Double(durationMs) / 1000.0
      }
      testEventHook?(
        CapturedTelemetryEvent(
          name: "limb.failure_observed",
          stringProps: [
            "limb": limb, "operation": operation, "result": result,
            "error_category": errorCategory,
          ],
          intProps: intProps,
          doubleProps: doubleProps))
    #endif
    postHogLane.capture("limb.failure_observed", properties: props)
  }

  /// #2093: a cloud pre-warm request is leaving, on the user's own API key.
  ///
  /// THE DENOMINATOR IS THE POINT. Before #2093 we warmed on every launch, every
  /// foreground and every recording start, which is one extra provider request
  /// per dictation charged to the user's quota — and `rate_or_quota` became the
  /// largest cloud polish failure we have (442 events / 4 users / 60 days).
  /// #2093 removes Gemini's warm-up entirely and gates OpenAI/Claude on cold.
  /// Two ratios say whether that worked, and NEITHER has a 1.0 baseline — an
  /// earlier draft claimed one "by construction" and that was wrong. Warm-ups
  /// also fire at launch and at foreground (`AppLifecycleCoordinator`), which
  /// produce a numerator with no take behind them, and a take ending in
  /// `llm.polish_skipped` produces one with no denominator event. Both push the
  /// old value ABOVE 1. So state each ratio and measure it, never assume it:
  ///   - per attempted polish: this event over
  ///     (`llm.polish_completed` + `llm.polish_failed`)
  ///   - per eligible take: this event over
  ///     (`llm.polish_completed` + `llm.polish_failed` + `llm.polish_skipped`)
  /// Both per cloud user-day, split by provider, and both should FALL at the
  /// release that ships #2093. The fall is the evidence; the absolute level
  /// before it is not a number anyone has taken.
  ///
  /// Watching `rate_or_quota` fall instead would NOT be evidence: it moves with
  /// the user's own separate API usage and with provider policy, neither of
  /// which this change controls. Guardrail, never the measurement.
  ///
  /// Emitted after every key/model/construction guard, immediately before the
  /// request is sent — so it counts requests that actually leave, not intentions.
  ///
  /// `model` is RAW, matching `llm.polish_completed` / `llm.polish_failed`. That
  /// is deliberate and required by a founder decision (2026-08-15): runtime
  /// polish events keep the raw model, because bucketing makes "which model is
  /// failing" unanswerable and a static allowlist goes stale monthly. The
  /// deny-by-default projection applies to SETTINGS telemetry, not here — a
  /// reviewer seeing only that guard files this as a privacy P0, and it is not
  /// one. Metadata only, never key material.
  public func prewarmStarted(provider: String, model: String) {
    let props: [String: Any] = ["provider": provider, "model": model]
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "llm.prewarm_started",
          stringProps: ["provider": provider, "model": model]))
    #endif
    postHogLane.capture("llm.prewarm_started", properties: props)
  }

  /// #2641: one transient-failure retry of a polish call finished.
  ///
  /// `llm.polish_failed` records FINAL failures only, so until this event a
  /// retry that recovered left no row anywhere: 41 `rate_limited` rows in 60
  /// days said the retries had failed, and nothing could say how many had
  /// worked. One row per retry ATTEMPT: `provider`, `reason` (the classified
  /// reason of the failure that triggered it, `PolishFailureReason` raw values
  /// plus `url_error_<code>` for transport failures), `attempt` (1-based),
  /// `delay_ms` (what was slept before it), `succeeded`. Recovery rate =
  /// `succeeded = true` over all rows, per `provider` and `reason`. Metadata
  /// only, never content or key material.
  public func llmRetryCompleted(
    provider: String, reason: String, attempt: Int, delayMs: Int, succeeded: Bool
  ) {
    let props: [String: Any] = [
      "provider": provider,
      "reason": reason,
      "attempt": attempt,
      "delay_ms": delayMs,
      "succeeded": succeeded,
    ]
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "llm.retry_completed",
          stringProps: ["provider": provider, "reason": reason],
          intProps: ["attempt": attempt, "delay_ms": delayMs],
          boolProps: ["succeeded": succeeded]))
    #endif
    postHogLane.capture("llm.retry_completed", properties: props)
  }

  /// #1408: the microphone died (or the duration cap fired) while a recording was
  /// in flight. Fires on EVERY such interruption that reaches a recording exit —
  /// salvaged or not — so `dictation.completed`'s salvage count has a denominator.
  ///
  /// Deliberately NOT an error: a walked-away Bluetooth user is not our defect, so
  /// this must never page, email, or file a ticket (`sentry-vs-posthog-routing`).
  /// It ships as an observational counter with no threshold, because a threshold
  /// needs a baseline and we have none yet. Metadata only, never audio-derived.
  /// `takeID` (#1846) names WHICH dictation was interrupted. Omit-when-nil, same
  /// contract as `dictationInvoked`.
  public func audioCaptureInterrupted(
    cause: String, salvageAttempted: Bool, salvageSucceeded: Bool,
    terminalState: String, backend: String,
    recordingDurationMs: Int? = nil,
    takeID: String? = nil
  ) {
    var props: [String: Any] = [
      "cause": cause,
      "salvage_attempted": salvageAttempted,
      "salvage_succeeded": salvageSucceeded,
      "terminal_state": terminalState,
      "backend": backend,
    ]
    if let ms = recordingDurationMs { props["recording_duration_ms"] = ms }
    if let takeID { props["take_id"] = takeID }
    #if DEBUG
      var intProps: [String: Int] = [:]
      if let ms = recordingDurationMs { intProps["recording_duration_ms"] = ms }
      var stringProps = [
        "cause": cause, "terminal_state": terminalState, "backend": backend,
        "salvage_attempted": String(salvageAttempted),
        "salvage_succeeded": String(salvageSucceeded),
      ]
      // Read BACK OUT of `props` (#1846) so the test observes the value that
      // reaches PostHog, not a parallel copy. A blanket `compactMapValues` is wrong
      // here: this event's Bools are deliberately stringified above and an
      // as-String projection would silently drop them.
      if let takeID = props["take_id"] as? String {
        stringProps["take_id"] = takeID
      }
      testEventHook?(
        CapturedTelemetryEvent(
          name: "audio.capture_interrupted",
          stringProps: stringProps,
          intProps: intProps))
    #endif
    postHogLane.capture("audio.capture_interrupted", properties: props)
  }

  /// #1480: the Bluetooth cold-start education card. `action` is one of the
  /// fixed set `shown` / `dismissed` / `settings_opened` / `suppressed_by_setting`
  /// (event name `bt_awareness.<action>`); `reason` is present only for `dismissed`
  /// (`got_it` / `record_started` / `route_changed` / `setting_disabled` /
  /// `closed`). Content-free by construction: the closed vocab is owned by
  /// `BluetoothAwarenessPresenter`; no transcript, device name, or user text exists
  /// on this path.
  public func bluetoothAwareness(action: String, reason: String?) {
    let event = "bt_awareness.\(action)"
    var props: [String: Any] = [:]
    if let reason { props["reason"] = reason }
    #if DEBUG
      var stringProps: [String: String] = [:]
      if let reason { stringProps["reason"] = reason }
      testEventHook?(CapturedTelemetryEvent(name: event, stringProps: stringProps))
    #endif
    postHogLane.capture(event, properties: props)
  }

  /// #1578: one event per uninterrupted zero run whose frozen-device
  /// classification came back non-eligible. Records WHY stall recovery was
  /// refused; it does NOT assert the microphone died. Content-free by
  /// construction: three closed-vocabulary strings, never transcript, audio,
  /// device name, or UID — and no session or take identifier.
  public func zeroSignalRefused(
    reason: String,
    transport: String,
    failureShape: String
  ) {
    let event = "audio.zero_signal_refused"
    let props: [String: Any] = [
      "reason": reason,
      "transport": transport,
      "failure_shape": failureShape,
    ]
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: event,
          stringProps: [
            "reason": reason,
            "transport": transport,
            "failure_shape": failureShape,
          ]))
    #endif
    postHogLane.capture(event, properties: props)
  }

  /// #1845: one event per take that terminated at the VAD no-speech gate having
  /// passed every dead-air threshold. Sizes a population that until now emitted
  /// NOTHING countable — the existing Sentry breadcrumb is only visible when
  /// some other event fires, and a no-speech terminal fires none.
  ///
  /// Named for the terminal it observes, NOT for a presumed cause. The app knows
  /// the audio was below every energy floor; it does not know the microphone was
  /// muted, dead, or simply pointed at a quiet room, and a physical mute switch
  /// is frequently invisible to the host by design. Nothing here may be renamed
  /// to imply otherwise.
  ///
  /// Content-free by construction: counts, durations, magnitudes, closed-vocabulary
  /// transport strings, and the existing take key. Never transcript, audio,
  /// device name, or UID.
  ///
  /// **Every optional omits when nil rather than emitting a sentinel, and
  /// `peakAudioLevel` is optional for exactly that reason.** An exact zero is the
  /// signature of a digitally dead channel (#1809), so defaulting a missing
  /// reading to `0` would manufacture the most diagnostically loaded value in the
  /// dataset and make absent data indistinguishable from the finding this event
  /// exists to detect.
  public func vadGateNoSpeech(
    backend: String,
    mode: String,
    rawSampleCount: Int,
    peakAudioLevel: Float?,
    wholeBufferRMS: Float?,
    maxWindowRMS: Float?,
    durationMs: Int?,
    effectiveTransport: String?,
    selectedTransport: String?,
    inputSelectionMode: String?,
    inputDeviceKind: String?,
    captureNativeRateHz: Double?,
    captureNativeChannelCount: Int?,
    captureInputChannel: Int?,
    takeID: String?,
    advisoryEligible: Bool
  ) {
    let event = "audio.vad_gate_no_speech"
    // #3834: `advisory_eligible` is whether this dead-air take SELECTED the
    // "Audio isn't capturing" advisory (true only above the advisory bar). It
    // is selection, not confirmed display: a higher-priority terminal reason
    // can still own the pill. Rows from releases before #3834 lack it, and
    // there every dead-air take was eligible.
    var props: [String: Any] = [
      "backend": backend,
      "mode": mode,
      "raw_sample_count": rawSampleCount,
      "advisory_eligible": advisoryEligible,
    ]
    // Float -> Double at the boundary: PostHog carries numbers as Double and the
    // DEBUG hook has a Double bucket and no Float one.
    if let peakAudioLevel { props["peak_audio_level"] = Double(peakAudioLevel) }
    if let wholeBufferRMS { props["whole_buffer_rms"] = Double(wholeBufferRMS) }
    if let maxWindowRMS { props["max_window_rms"] = Double(maxWindowRMS) }
    if let durationMs { props["duration_ms"] = durationMs }
    if let effectiveTransport { props["effective_transport"] = effectiveTransport }
    if let selectedTransport { props["selected_transport"] = selectedTransport }
    if let inputSelectionMode { props["input_selection_mode"] = inputSelectionMode }
    if let inputDeviceKind { props["input_device_kind"] = inputDeviceKind }
    if let captureNativeRateHz { props["capture_native_rate_hz"] = captureNativeRateHz }
    if let captureNativeChannelCount {
      props["capture_native_channel_count"] = captureNativeChannelCount
    }
    if let captureInputChannel { props["capture_input_channel"] = captureInputChannel }
    if let takeID { props["take_id"] = takeID }
    #if DEBUG
      // Read BACK OUT of the emitted payload so a test observes what PostHog
      // receives rather than what the caller passed — the #1846 pattern.
      var stringProps: [String: String] = ["backend": backend, "mode": mode]
      for key in [
        "effective_transport", "selected_transport", "input_selection_mode", "input_device_kind",
        "take_id",
      ] {
        if let value = props[key] as? String { stringProps[key] = value }
      }
      var intProps: [String: Int] = ["raw_sample_count": rawSampleCount]
      for key in ["duration_ms", "capture_native_channel_count", "capture_input_channel"] {
        if let value = props[key] as? Int { intProps[key] = value }
      }
      var doubleProps: [String: Double] = [:]
      for key in [
        "peak_audio_level", "whole_buffer_rms", "max_window_rms", "capture_native_rate_hz",
      ] {
        if let value = props[key] as? Double { doubleProps[key] = value }
      }
      var boolProps: [String: Bool] = [:]
      if let value = props["advisory_eligible"] as? Bool { boolProps["advisory_eligible"] = value }
      testEventHook?(
        CapturedTelemetryEvent(
          name: event, stringProps: stringProps, intProps: intProps, doubleProps: doubleProps,
          boolProps: boolProps))
      // Unlike `zeroSignalRefused`, this event DOES write a log line: #1845's Live
      // UAT needs a local witness it can correlate to the PostHog row by take key,
      // and verifying through PostHog alone is what made the sibling's UAT hard.
      Task {
        await AppLogger.shared.log(
          "vad_gate_no_speech mode=\(mode) samples=\(rawSampleCount) "
            + "peak=\(peakAudioLevel.map { "\($0)" } ?? "nil") "
            + "wholeRms=\(wholeBufferRMS.map { "\($0)" } ?? "nil") "
            + "maxWindowRms=\(maxWindowRMS.map { "\($0)" } ?? "nil") "
            + "transport=\(effectiveTransport ?? "nil") kind=\(inputDeviceKind ?? "nil") "
            + "take=\(takeID ?? "nil") advisory=\(advisoryEligible)",
          level: .info, category: "Telemetry")
      }
    #endif
    postHogLane.capture(event, properties: props)
  }

  // MARK: - #1884 outcome distribution

  /// A dictation was ACCEPTED and a session minted. The denominator.
  ///
  /// Deliberately minimal — this event exists to be counted. Every fact worth
  /// knowing about a take is on its `dictation.terminal` row, and duplicating
  /// them here would create two places to keep in step.
  ///
  /// Its whole value is subtraction: a take with a `dictation.started` and no
  /// `dictation.terminal` crashed, hung, was force-quit, or lost its telemetry.
  /// That population is invisible in every other event we emit, and it is the
  /// honest limit on any reliability number built from terminals alone.
  ///
  /// Content-free: an opaque take key and a closed-vocabulary backend name.
  public func dictationStarted(takeID: String, backend: String, model: ASRModelAttribution?) {
    let event = "dictation.started"
    var props: [String: Any] = ["take_id": takeID, "backend": backend]
    // #3546 §3.7 T1: the only row a crashed take has, so it carries the model
    // known at acceptance (absent while the take's model is still undecided).
    props.addModelAttribution(model)
    // #2958: acceptance opens the take's record-start summary. Opened HERE, on the
    // denominator, so a marker for a take that was never accepted has nowhere to land.
    takeStages.open(takeID: takeID)
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: event, stringProps: ["take_id": takeID, "backend": backend]
        ).withModelProperties(props))
      // Logged for the same reason the terminal is: without it, Live UAT can see
      // endings but not beginnings, and the one number this event exists to
      // produce — started takes that never reported an ending — is unverifiable
      // outside PostHog.
      Task {
        await AppLogger.shared.log(
          "dictation_started take=\(takeID) backend=\(backend) asr_model=\(model?.identity.name ?? "unknown")",
          level: .info, category: "Telemetry")
      }
    #endif
    postHogLane.capture(event, properties: props)
  }

  /// A dictation ENDED, and this is what happened to it.
  ///
  /// `result` is one of the terminal labels the app already uses
  /// internally; `reason` is a `TerminalNoticeReason` raw value, present only
  /// when `result` is `failed`. Neither vocabulary is invented here — both ship
  /// today, which is the whole point (founder 2026-07-31: "the backend system
  /// just needs to match our existing reporting system").
  ///
  /// **`result: "failed"` is NOT "ASR failed".** It spans permission, microphone,
  /// capture, processing and ASR causes, and it EXCLUDES `asr_interrupted`,
  /// which is its own terminal. Anyone deriving an ASR-impact rate must select
  /// reasons explicitly rather than counting this label.
  ///
  /// **Count DISTINCT `take_id`, never rows.** A healthy take also emits a
  /// `dictation.completed` row; adding event counts double-counts it.
  ///
  /// The attribution block is present only for `zero_signal` and the
  /// empty-decode terminal — the two terminals #1890 is about. #1920 renamed the
  /// latter from `asr_empty_with_speech` to `asr_empty_despite_audio`, so a query
  /// spanning that release boundary must accept BOTH tokens. Every one of
  /// those fields omits when nil and NEVER defaults: an exact zero is the
  /// signature of a digitally dead channel (#1809), so a manufactured `0` would
  /// be indistinguishable from the finding this data exists to detect.
  ///
  /// Content-free: labels, counts, magnitudes, durations, and closed-vocabulary
  /// transport / device-class strings. Never a device UID, name, or model; never
  /// audio; never transcript.
  public func dictationTerminal(
    takeID: String,
    backend: String,
    result: String,
    reason: String?,
    // #3546 §3.7 T1: the take's frozen model and how far it got; nil omits
    // the keys (unknown), never a guess.
    model: ASRModelAttribution?,
    inputDeviceKind: String? = nil,
    effectiveTransport: String? = nil,
    selectedTransport: String? = nil,
    inputSelectionMode: String? = nil,
    wholeBufferRMS: Float? = nil,
    maxWindowRMS: Float? = nil,
    peakAudioLevel: Float? = nil,
    durationMs: Int? = nil,
    captureNativeRateHz: Double? = nil,
    captureNativeChannelCount: Int? = nil,
    // #2664: the device input channel the capture took (0 = default). Additive,
    // defaulted, omit-when-nil like the count beside it.
    captureInputChannel: Int? = nil,
    // #2087: ADDITIVE and defaulted, so every existing call site and every
    // existing query keeps working. An Escape Recovery session concludes
    // `.completed`, so without this the ordinary terminal row would report it as
    // a normal dictation; minting another `result` label would instead change
    // the vocabulary every existing chart reads.
    deliveryDisposition: String? = nil,
    // #2184: ADDITIVE and defaulted. All four omit when nil, and nil is the
    // correct reading rather than a gap — a take that concluded before the
    // conditioner ran has no conditioning to report. Never defaulted to a
    // number: a manufactured `1.0` ratio would say "the VAD kept everything"
    // about a take the VAD never saw, which is the opposite of the finding
    // this dimension exists to surface.
    vadRawSampleCount: Int? = nil,
    vadFilteredSampleCount: Int? = nil,
    vadRetainedRatio: Double? = nil,
    vadConditioningReason: String? = nil,
    /// #5109: `configured` / `skip_polish` frozen on the minted take; nil omits.
    polishIntent: String? = nil
  ) {
    let event = "dictation.terminal"
    var props: [String: Any] = [
      "take_id": takeID,
      "backend": backend,
      "result": result,
    ]
    if let reason { props["reason"] = reason }
    if let deliveryDisposition { props["delivery_disposition"] = deliveryDisposition }
    if let inputDeviceKind { props["input_device_kind"] = inputDeviceKind }
    if let effectiveTransport { props["effective_transport"] = effectiveTransport }
    if let selectedTransport { props["selected_transport"] = selectedTransport }
    if let inputSelectionMode { props["input_selection_mode"] = inputSelectionMode }
    // Float -> Double at the boundary: PostHog carries numbers as Double.
    if let wholeBufferRMS { props["whole_buffer_rms"] = Double(wholeBufferRMS) }
    if let maxWindowRMS { props["max_window_rms"] = Double(maxWindowRMS) }
    if let peakAudioLevel { props["peak_audio_level"] = Double(peakAudioLevel) }
    if let durationMs { props["duration_ms"] = durationMs }
    if let captureNativeRateHz { props["capture_native_rate_hz"] = captureNativeRateHz }
    if let captureNativeChannelCount {
      props["capture_native_channel_count"] = captureNativeChannelCount
    }
    if let captureInputChannel { props["capture_input_channel"] = captureInputChannel }
    if let vadRawSampleCount { props["vad_raw_sample_count"] = vadRawSampleCount }
    if let vadFilteredSampleCount { props["vad_filtered_sample_count"] = vadFilteredSampleCount }
    if let vadRetainedRatio { props["vad_retained_ratio"] = vadRetainedRatio }
    if let vadConditioningReason { props["vad_conditioning_reason"] = vadConditioningReason }
    if let polishIntent { props["polish_intent"] = polishIntent }
    props.addModelAttribution(model)
    // #2958: the record-start summary (#1780's three boundaries) rides on the terminal
    // row. Consumed exactly once; a take with no open entry (pre-acceptance failure,
    // evicted, or already closed) renders NO `vad_stage_reached` rather than a
    // fabricated `none`, so absence keeps meaning "no summary", not "nothing reached".
    if let summary = takeStages.close(takeID: takeID) {
      props.merge(summary.terminalProperties) { current, _ in current }
    }
    #if DEBUG
      var stringProps: [String: String] = [
        "take_id": takeID, "backend": backend, "result": result,
      ]
      if let reason { stringProps["reason"] = reason }
      for key in [
        "input_device_kind", "effective_transport", "selected_transport", "input_selection_mode",
        "delivery_disposition", "vad_conditioning_reason", "learned_check_arm",
        "learned_check_fallback_reason", "learned_check_checker_identity",
        "learned_check_checker_status",
        "vad_stage_reached", "vad_backend", "vad_input_route", "polish_language_hint",
        "polish_setup_problem", "asr_model", "asr_model_revision", "asr_model_variant",
        "outside_stop_engine", "outside_stop_memory_pressure", "outside_stop_polish_result",
        "silent_mic_notice", "polish_intent", "memory_pressure", "fast_bluetooth_support",
        "fast_bluetooth_start",
        "fast_bluetooth_return", "fast_bluetooth_kind", "fast_bluetooth_model",
      ] {
        if let value = props[key] as? String { stringProps[key] = value }
      }
      var intProps: [String: Int] = [:]
      for key in [
        "duration_ms", "capture_native_channel_count", "capture_input_channel",
        "vad_raw_sample_count", "vad_filtered_sample_count", "learned_check_flagged",
        "learned_check_approved", "learned_check_applied", "learned_check_contested",
        "learned_check_accent_applied",
        "learned_check_latency_ms", "outside_stop_generation", "fast_bluetooth_switches",
        "silent_mic_start_ms", "silent_mic_length_ms",
      ] {
        if let value = props[key] as? Int { intProps[key] = value }
      }
      var doubleProps: [String: Double] = [:]
      for key in [
        "whole_buffer_rms", "max_window_rms", "peak_audio_level", "capture_native_rate_hz",
        "vad_retained_ratio", "vad_monitor_to_first_chunk_ms", "vad_first_chunk_latency_ms",
      ] {
        if let value = props[key] as? Double { doubleProps[key] = value }
      }
      var boolProps: [String: Bool] = [:]
      for key in [
        "vad_ready", "vad_model_reused", "vad_first_chunk_should_stop", "asr_model_loaded",
        "asr_model_inference_reached", "silent_mic_cleared", "fast_bluetooth_on",
        "fast_bluetooth_ready", "reloaded_during_capture",
      ] {
        if let value = props[key] as? Bool { boolProps[key] = value }
      }
      testEventHook?(
        CapturedTelemetryEvent(
          name: event, stringProps: stringProps, intProps: intProps, doubleProps: doubleProps,
          boolProps: boolProps))
      // The attribution fields are logged as ABSENT-or-value rather than
      // omitted, because their absence is the thing worth reading: a signal-free
      // terminal that logs `peak=absent` is a wiring defect, and a terminal that
      // logs `peak=0.0` is the #1809 dead-channel finding. Rendered from
      // `doubleProps`, so a value dropped at the vendor boundary is dropped here
      // too and Live UAT sees the same payload PostHog will.
      let energy: String =
        ["peak_audio_level", "whole_buffer_rms", "max_window_rms"]
        .map { (key: String) -> String in
          let value = doubleProps[key].map { String($0) } ?? "absent"
          return "\(key)=\(value)"
        }
        .joined(separator: " ")
      Task {
        await AppLogger.shared.log(
          "dictation_terminal result=\(result) reason=\(reason ?? "nil") "
            + "take=\(takeID) backend=\(backend) "
            + "device=\(stringProps["input_device_kind"] ?? "absent") \(energy) "
            // #2184: rendered ABSENT-or-value for the same reason as the energy
            // triple above. `vad_retained=absent` on a completed take is a
            // wiring defect; a low value is the finding.
            + "vad_retained=\(doubleProps["vad_retained_ratio"].map { String($0) } ?? "absent") "
            + "vad_reason=\(stringProps["vad_conditioning_reason"] ?? "absent") "
            // #2958: the folded record-start summary, ABSENT-or-value for the same
            // reason: `vad_stage=absent` on an accepted take is a ledger defect.
            + "vad_stage=\(stringProps["vad_stage_reached"] ?? "absent") "
            // #3546: ABSENT-or-value, so Live UAT reads the model PostHog gets.
            + "asr_model=\(stringProps["asr_model"] ?? "absent") "
            + "asr_model_inference_reached="
            + "\(boolProps["asr_model_inference_reached"].map { String($0) } ?? "absent") "
            // #5325: the writing process, kept LAST so the UAT log reader's `take= backend=`
            // prefix stays intact. Local DEBUG log only; never a telemetry property.
            + "pid=\(ProcessInfo.processInfo.processIdentifier)",
          level: .info, category: "Telemetry")
      }
    #endif
    recordInDiagnosticsDiary(.terminal, props)
    postHogLane.capture(event, properties: props)
  }

  /// Heartpath 5b (#1520): a completed take came back zero-signal, so the fenced
  /// retire primitive was invoked. `retireAction` records whether teardown
  /// actually ran (`retired`) or was a fenced no-op. Content-free by
  /// construction: closed-vocabulary transport / route / policy / shape strings,
  /// booleans, and elapsed ms — never transcript, audio, device name, or UID.
  public func deadMicRetireAttempted(
    transport: String,
    selectedTransport: String?,
    failureShape: String,
    healthGuessRefused: Bool,
    warmPolicy: String,
    retireAction: String,
    msSinceLastGood: Int?,
    routeFallbackReason: String?,
    /// #1846: which dictation this retire happened during. Omit-when-nil.
    takeID: String? = nil
  ) {
    let event = "audio.dead_mic_retire_attempted"
    var props: [String: Any] = [
      "transport": transport,
      "failure_shape": failureShape,
      "health_guess_refused": healthGuessRefused,
      "warm_policy": warmPolicy,
      "retire_action": retireAction,
    ]
    if let selectedTransport { props["selected_transport"] = selectedTransport }
    if let msSinceLastGood { props["ms_since_last_good"] = msSinceLastGood }
    if let routeFallbackReason { props["route_fallback_reason"] = routeFallbackReason }
    if let takeID { props["take_id"] = takeID }
    #if DEBUG
      var stringProps: [String: String] = [
        "transport": transport,
        "failure_shape": failureShape,
        "warm_policy": warmPolicy,
        "retire_action": retireAction,
      ]
      if let selectedTransport { stringProps["selected_transport"] = selectedTransport }
      if let routeFallbackReason { stringProps["route_fallback_reason"] = routeFallbackReason }
      // #1846: read BACK OUT of the emitted payload so the test observes what
      // PostHog receives. Not a blanket as-String projection: this event's Bool and
      // Int values are deliberately split across typed buckets below.
      if let takeID = props["take_id"] as? String { stringProps["take_id"] = takeID }
      var intProps: [String: Int] = [:]
      if let msSinceLastGood { intProps["ms_since_last_good"] = msSinceLastGood }
      testEventHook?(
        CapturedTelemetryEvent(
          name: event, stringProps: stringProps, intProps: intProps,
          boolProps: ["health_guess_refused": healthGuessRefused]))
      Task {
        await AppLogger.shared.log(
          "dead_mic_retire_attempted transport=\(transport) shape=\(failureShape) "
            + "action=\(retireAction) health_guess_refused=\(healthGuessRefused) "
            + "warm_policy=\(warmPolicy)",
          level: .info, category: "Audio")
      }
    #endif
    postHogLane.capture(event, properties: props)
  }

  /// Heartpath 5b (#1520): a pending dead-mic watch resolved — a LATER take
  /// either recovered (audio flowed again) or retired again. Same content-free
  /// boundary as `deadMicRetireAttempted`.
  public func deadMicRecovery(
    recovered: Bool,
    resolution: String,
    retireShape: String,
    retireTransport: String,
    recoveryTransport: String,
    transportChanged: Bool,
    gapMs: Int
  ) {
    let event = "audio.dead_mic_recovery"
    let props: [String: Any] = [
      "recovered": recovered,
      "resolution": resolution,
      "retire_shape": retireShape,
      "retire_transport": retireTransport,
      "recovery_transport": recoveryTransport,
      "transport_changed": transportChanged,
      "gap_ms": gapMs,
    ]
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: event,
          stringProps: [
            "resolution": resolution,
            "retire_shape": retireShape,
            "retire_transport": retireTransport,
            "recovery_transport": recoveryTransport,
          ],
          intProps: ["gap_ms": gapMs],
          boolProps: ["recovered": recovered, "transport_changed": transportChanged]))
      Task {
        await AppLogger.shared.log(
          "dead_mic_recovery recovered=\(recovered) resolution=\(resolution) "
            + "retire_transport=\(retireTransport) recovery_transport=\(recoveryTransport) "
            + "gap_ms=\(gapMs)",
          level: .info, category: "Audio")
      }
    #endif
    postHogLane.capture(event, properties: props)
  }

  public func dictationCompleted(
    result: String, inputMode: String, asrBackend: String,
    model: ASRModelAttribution?,
    llmProvider: String?, fillerRemoval: Bool,
    targetApp: String?, pasteResult: String?,
    deliveryOutcome: String? = nil,
    /// #5331: `PasteCGEventFailureReason.rawValue` and the stop chord's modifier clear label;
    /// nil omits each key.
    pasteCGEventFailure: String? = nil,
    pasteModifierClear: String? = nil,
    /// #5331 Phase B: the held-key paste wait's closed label and its waited milliseconds; nil
    /// omits each key.
    pasteKeyWait: String? = nil,
    pasteKeyWaitMs: Int? = nil,
    /// #3423: the record-start focus-owner state, one of five closed values; nil omits the key.
    focusOwnerState: String? = nil,
    e2eSeconds: Double, asrSeconds: Double?, llmSeconds: Double?,
    itnRan: Bool? = nil, itnChanged: Bool? = nil, itnFloorDelivered: Bool? = nil,
    itnSkipReason: String? = nil, itnLatencyMs: Double? = nil,
    itnLenBefore: Int? = nil, itnLenAfter: Int? = nil,
    punctuationStatus: String? = nil, punctuationRulesFired: Int? = nil,
    punctuationLanguage: String? = nil, punctuationResolutionSource: String? = nil,
    cleanupLanguage: String? = nil, cleanupLanguageSource: String? = nil,
    cleanupLanguageBucket: String? = nil,
    emojiInInput: Int? = nil, emojiDropped: Int? = nil, emojiRestored: Int? = nil,
    emojiRestoreIncomplete: Bool? = nil, emojiLatencyMs: Double? = nil,
    englishSpelling: String? = nil, spellingSwaps: Int? = nil,
    recordingSeconds: Double? = nil, stopReason: String? = nil,
    historySaveStatus: String? = nil, historySaveErrorClass: String? = nil,
    historyCommitQueueMs: Int? = nil, historyCommitMs: Int? = nil,
    selectedTransport: String? = nil, effectiveTransport: String? = nil,
    routeReason: String? = nil, routeFallbackReason: String? = nil,
    inputSelectionMode: String? = nil, outputTransport: String? = nil,
    routeResolutionSource: String? = nil,
    inputResolutionSource: String? = nil,
    // #1434: capture-health + salvage (absent -> keys omitted).
    captureNativeRateHz: Double? = nil, captureRingDropCount: Int? = nil,
    captureConverterErrorCount: Int? = nil, captureZeroOutputCount: Int? = nil,
    captureRateDivergenceDetected: Bool? = nil, captureFormatStabilized: Bool? = nil,
    captureRebuiltForFormat: Bool? = nil, captureNativeChannelCount: Int? = nil,
    captureInputChannel: Int? = nil,
    salvagedLeadTrimMs: Int? = nil,
    interruptedBy: String? = nil,
    asrSalvageOutcome: String? = nil,
    asrRetryOutcome: String? = nil,
    /// #2958 phase 2: the facts that rode `asr.completed` until
    /// `telemetry_policy_version` 2. Present exactly when that row used to
    /// fire (ASR latency measured); nil omits every key.
    asr: AsrCompletionTelemetry? = nil,
    /// #2958 phase 2: the facts that rode `paste.completed`. `pasteLatencyMs`
    /// is the population marker a reader filters on (`paste_result` alone is
    /// wider: it is set from the tier with or without a latency); the
    /// insertion fields travel only alongside it.
    pasteLatencyMs: Int? = nil,
    pasteInsertion: PasteInsertionTelemetry = .init(),
    /// #1846: which dictation this event belongs to. Omit-when-nil.
    takeID: String? = nil,
    /// #5109: `configured` / `skip_polish` frozen on the minted take; nil omits.
    polishIntent: String? = nil,
    /// #5414: the take's speech model ID (`cohere-large`, `cohere-small`) and why its text may not
    /// cover the whole recording (`cut_short`, `repeated`). Closed values, never text; nil omits.
    speechModel: String? = nil,
    asrIncomplete: String? = nil
  ) {
    var props: [String: Any] = [
      "result": result,
      "input_mode": inputMode,
      "asr_backend": asrBackend,
      "filler_removal": fillerRemoval,
      // #2970: the four `*_seconds` on this event travel as Double, the same type
      // as `$value`. They were `String(format: "%.3f")`, which typed the PostHog
      // property as String on first sight, so the insight builder offered no
      // numeric aggregation and every HogQL reader wrapped it in `toFloat`
      // (`toFloat` accepts a number, so those readers keep working across the
      // release boundary). Split any trend on the raw property at that release.
      "e2e_seconds": e2eSeconds,
      "$value": e2eSeconds,
    ]
    props.addModelAttribution(model)
    // #1060: how long the user actually spoke (distinct from e2e processing time)
    // + why the recording stopped. Metadata only (telemetry-privacy-boundary).
    if let rec = recordingSeconds { props["recording_seconds"] = rec }
    if let sr = stopReason { props["stop_reason"] = sr }
    // #1408: which interruption cut this dictation short. Present only when the
    // recording was salvaged after the mic died or the duration cap fired.
    if let ib = interruptedBy { props["interrupted_by"] = ib }
    // #1707: which ASR/XPC-helper salvage outcome preceded this completion.
    // Present only for a dictation that survived a live-recording ASR crash.
    if let aso = asrSalvageOutcome { props["asr_salvage_outcome"] = aso }
    // #1707 Phase 2: present only for a dictation rescued by the one live
    // retry over a post-capture decode failure.
    if let aro = asrRetryOutcome { props["asr_retry_outcome"] = aro }
    // #1434: capture-health facts + salvage marker (fleet visibility across
    // Bluetooth device models; counters omitted when zero at the call site).
    if let rate = captureNativeRateHz { props["capture_native_rate_hz"] = Int(rate) }
    if let drops = captureRingDropCount { props["capture_ring_drop_count"] = drops }
    if let errs = captureConverterErrorCount { props["capture_converter_error_count"] = errs }
    if let zeros = captureZeroOutputCount { props["capture_zero_output_count"] = zeros }
    if let div = captureRateDivergenceDetected { props["capture_rate_divergence_detected"] = div }
    if let stab = captureFormatStabilized { props["capture_format_stabilized"] = stab }
    if let rebuilt = captureRebuiltForFormat { props["capture_rebuilt_for_format"] = rebuilt }
    if let channels = captureNativeChannelCount { props["capture_native_channel_count"] = channels }
    // #2664: which device input channel the capture took (0 = default). Omit when
    // nil (not measured); 0 is a real measurement and travels.
    if let channel = captureInputChannel { props["capture_input_channel"] = channel }
    if let trim = salvagedLeadTrimMs { props["salvaged_lead_trim_ms"] = trim }
    if let p = llmProvider { props["llm_provider"] = p }
    if let a = targetApp { props["target_app"] = a }
    if let state = focusOwnerState { props["focus_owner_state"] = state }
    if let pr = pasteResult { props["paste_result"] = pr }
    if let deliveryOutcome { props["delivery_outcome"] = deliveryOutcome }
    if let pasteCGEventFailure { props["paste_cgevent_failure"] = pasteCGEventFailure }
    if let pasteModifierClear { props["paste_modifier_clear"] = pasteModifierClear }
    if let pasteKeyWait { props["paste_key_wait"] = pasteKeyWait }
    if let pasteKeyWaitMs { props["paste_key_wait_ms"] = pasteKeyWaitMs }
    if let asr = asrSeconds { props["asr_seconds"] = asr }
    if let llm = llmSeconds { props["llm_seconds"] = llm }
    // #145: deterministic ITN facts (metadata only — `telemetry-privacy-boundary`).
    if let r = itnRan { props["itn_ran"] = r }
    if let c = itnChanged { props["itn_changed"] = c }
    if let fd = itnFloorDelivered { props["itn_floor_delivered"] = fd }
    if let sr = itnSkipReason { props["itn_skip_reason"] = sr }
    if let lat = itnLatencyMs { props["itn_latency_ms"] = lat }  // #2980: Double
    if let lb = itnLenBefore { props["itn_len_before"] = lb }
    if let la = itnLenAfter { props["itn_len_after"] = la }
    // #2450: what the spoken-punctuation start-word pass did (a closed vocabulary), how many
    // commands it rewrote (an Int on the wire), the language the routing used and which resolver
    // rung answered. A routing fact on the EXISTING row, never content or a precision claim. The
    // status and count are absent on the English route when no start word is configured; the language is `en` there, which
    // `cleanup_language` cannot say when the language was never resolved.
    if let ps = punctuationStatus { props["punctuation_status"] = ps }
    if let pr = punctuationRulesFired { props["punctuation_rules_fired"] = pr }
    if let pl = punctuationLanguage { props["punctuation_language"] = pl }
    if let prs = punctuationResolutionSource { props["punctuation_resolution_source"] = prs }
    // #2614: the language the cleanup chain ran under, its source and bucket
    // (metadata only — `telemetry-privacy-boundary`; never the score).
    if let cl = cleanupLanguage { props["cleanup_language"] = cl }
    if let cs = cleanupLanguageSource { props["cleanup_language_source"] = cs }
    if let cb = cleanupLanguageBucket { props["cleanup_language_bucket"] = cb }
    // #761: deterministic emoji-restore facts (counts only — `telemetry-privacy-boundary`).
    // Present for dictations that ran the guard: AFM, plus local Ollama on the fixed L3
    // prompt since #1948. A dashboard reading `emoji_*` as Apple-Intelligence-only silently
    // widens on that release boundary and must be re-scoped by provider.
    if let ein = emojiInInput { props["emoji_in_input"] = ein }
    if let ed = emojiDropped { props["emoji_dropped"] = ed }
    if let er = emojiRestored { props["emoji_restored"] = er }
    if let inc = emojiRestoreIncomplete { props["emoji_restore_incomplete"] = inc }
    if let elat = emojiLatencyMs { props["emoji_latency_ms"] = elat }  // #2980: Double
    // #3124: present only on a British take. `spelling_swaps` counts accepted swaps and is absent
    // when no spelling pass ran; neither proves the delivered text is British.
    if let spelling = englishSpelling { props["english_spelling"] = spelling }
    if let swaps = spellingSwaps { props["spelling_swaps"] = swaps }
    // #1167: degraded-save dimension. `succeeded` | `failed`; on failure a
    // normalized class (`full_disk`/`permission_denied`/`read_only`/`unknown`).
    // The top-line success metric is "completed AND history_save_status != failed".
    if let hss = historySaveStatus { props["history_save_status"] = hss }
    if let hec = historySaveErrorClass { props["history_save_error_class"] = hec }
    // #4930 phase 2: how long this take's History commit queued behind earlier History work and
    // then ran (Int ms, monotonic clock). Present when the commit command ran and was measured,
    // saved or failed; absent when no command ran (DEBUG fault, admission refusal).
    if let queued = historyCommitQueueMs { props["history_commit_queue_ms"] = queued }
    if let commit = historyCommitMs { props["history_commit_ms"] = commit }
    // #1376: effective-device telemetry — which mic was selected vs actually
    // used, plus route reason + selection mode + output transport. Metadata only
    // (low-cardinality transport/reason strings, `telemetry-privacy-boundary`).
    // Query by presence; older app builds simply omit these keys.
    if let st = selectedTransport { props["selected_transport"] = st }
    if let et = effectiveTransport { props["effective_transport"] = et }
    if let rr = routeReason { props["route_reason"] = rr }
    if let rfr = routeFallbackReason { props["route_fallback_reason"] = rfr }
    if let ism = inputSelectionMode { props["input_selection_mode"] = ism }
    if let ot = outputTransport { props["output_transport"] = ot }
    if let rrs = routeResolutionSource { props["route_resolution_source"] = rrs }
    if let takeID { props["take_id"] = takeID }
    if let polishIntent { props["polish_intent"] = polishIntent }
    if let speechModel { props["speech_model"] = speechModel }
    if let asrIncomplete { props["asr_incomplete"] = asrIncomplete }
    // #1714: WHY the microphone was chosen. One word from
    // `route_resolution_source` above and a different question entirely.
    // Set BEFORE the hook below, which now DERIVES from `props` — a line added
    // after it would ship to PostHog and be invisible to every test.
    if let irs = inputResolutionSource { props["input_resolution_source"] = irs }
    // #2958 phase 2: the ASR and paste facts that were their own rows. Every
    // folded key is unique on this row (`cold_start` / `char_count` take the
    // `asr_` prefix; `backend`, `result`, `tier`, `latency_*`, `$value`,
    // `target_app`, `take_id` were copies of keys above and are dropped). The
    // assert keeps that true when a key is added on either side.
    if let asr {
      assert(
        Set(asr.properties.keys).isDisjoint(with: props.keys),
        "asr fold collides with a dictation.completed key")
      props.merge(asr.properties) { current, _ in current }
    }
    if let ms = pasteLatencyMs {
      props["paste_latency_ms"] = ms
      // Same family as `asr_seconds` / `llm_seconds` (RULE:
      // value-slot-carries-seconds-for-durations); `$value` stays e2e.
      props["paste_seconds"] = Double(ms) / 1000.0
      assert(
        Set(pasteInsertion.properties.keys).isDisjoint(with: props.keys),
        "paste fold collides with a dictation.completed key")
      props.merge(pasteInsertion.properties) { current, _ in current }
    }
    #if DEBUG
      // #1846: the hook now DERIVES from the payload that PostHog receives.
      // `reportDictationCompleted` previously built a parallel `hookStringProps`
      // dictionary and emitted it under this event's name while the real payload was
      // assembled here with no hook at all — so a test could assert a key and pass
      // with the production line deleted. The mirror is gone; this is the one
      // authority. Every key the mirror carried is present in `props`, verified key
      // by key before the swap, so this is strictly wider than what tests could see.
      testEventHook?(
        CapturedTelemetryEvent(
          name: "dictation.completed",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: props.compactMapValues { $0 as? Int },
          doubleProps: props.compactMapValues { $0 as? Double },
          boolProps: props.compactMapValues { $0 as? Bool }))
    #endif
    recordInDiagnosticsDiary(.completed, props)
    postHogLane.capture("dictation.completed", properties: props)
  }

  public func dictationCanceled(stage: String, reason: String, durationSeconds: Double?) {
    var props: [String: Any] = ["stage": stage, "reason": reason]
    if let d = durationSeconds {
      props["duration_seconds"] = d  // #2980: Double
      props["$value"] = d
    }
    postHogLane.capture("dictation.canceled", properties: props)
  }

  /// #1060: the approaching-cap warning was shown to the user (~1 min before the
  /// recording-duration cap). Counts the population that records long enough to
  /// near the cap — near-zero today; a rising count is the signal to invest in
  /// full long-form mode (#344). Metadata only.
  public func recordingCapWarningShown(
    backend: String,
    capSeconds: Double,
    /// #1846: which dictation neared the cap. Omit-when-nil, matching every other
    /// take-keyed event — the caller on the live warning path always supplies one.
    takeID: String? = nil
  ) {
    // #1846: ONE payload, with the DEBUG hook derived from it. A second literal
    // for the hook is how a wire test comes to assert a key the real capture
    // never sent — the shape this epic found in four separate emitter families.
    var props: [String: Any] = ["asr_backend": backend, "cap_seconds": capSeconds]
    if let takeID { props["take_id"] = takeID }
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "recording.cap_warning_shown",
          stringProps: props.compactMapValues { $0 as? String },
          doubleProps: props.compactMapValues { $0 as? Double }))
    #endif
    postHogLane.capture("recording.cap_warning_shown", properties: props)
  }

  // MARK: - Pipeline Steps

  /// Issue #445: emit a `wedge_detected` PostHog event when the pipeline
  /// watcher fires on a wedged model load. Companion to the Sentry event
  /// captured by `SentryBreadcrumb.captureError(category: .modelLoadWedged)`
  /// at the same call site. Sentry gives breadcrumb-chain diagnostic depth;
  /// PostHog gives population-level counting and per-user retention joins.
  ///
  /// Snapshot fields are optional and additive (sourced from
  /// `LoadProgressWatcher.snapshot`). Pre-snapshot callers omit them; the
  /// PostHog dashboard treats them as nullable.
  public func modelLoadWedged(
    backend: String,
    stage: String,
    silenceMs: Int? = nil,
    observedMaxGapMs: Int? = nil,
    observedPhase: String? = nil,
    signalCountTotal: Int? = nil,
    firstSignalLatencyMs: Int? = nil,
    totalAttemptDurationMs: Int? = nil
  ) {
    var properties: [String: Any] = [
      "backend": backend,
      "stage": stage,
      // #1348 D3 reconciliation: joinable with model_delivery.* datasets.
      "reason_class": "watchdog_fired",
      // #3735: the backend label and the delivery family share one spelling
      // ("parakeet", "whisper"), so the backend is the family.
      "family": backend,
    ]
    if let silenceMs { properties["silence_ms"] = silenceMs }
    if let observedMaxGapMs { properties["observed_max_gap_ms"] = observedMaxGapMs }
    if let observedPhase { properties["observed_phase"] = observedPhase }
    if let signalCountTotal { properties["signal_count_total"] = signalCountTotal }
    if let firstSignalLatencyMs { properties["first_signal_latency_ms"] = firstSignalLatencyMs }
    if let totalAttemptDurationMs {
      properties["total_attempt_duration_ms"] = totalAttemptDurationMs
    }
    postHogLane.capture("wedge_detected", properties: properties)
  }

  /// #636: contacts import completed. Privacy-safe by construction — emits the
  /// COUNT of contacts added and the trigger only, NEVER a name. The
  /// `check-contacts-data-flow.sh` hook allow-lists this as the one permitted
  /// telemetry sink in the contacts code.
  ///
  /// #2060: `$value` here is a COUNT, not a duration, and that is deliberate.
  /// PostHog's `$value` is a generic magnitude slot, and on an event that has no
  /// duration at all there is no unit to be inconsistent with. Kept as-is after
  /// the seconds sweep; the seconds convention binds duration-bearing emitters
  /// only. Do not "fix" this to a time.
  public func contactsImported(count: Int, trigger: String) {
    postHogLane.capture(
      "contacts_imported",
      properties: ["count": count, "$value": count, "trigger": trigger])
  }

  /// #2951: one row per Custom Words import that landed words (Settings >
  /// Your Words > Import, the only entry). Sibling of `contactsImported`.
  /// Cadence per_user_action, about 40 rows a month across the fleet (plan
  /// §3.6); reader: the imports-by-source HogQL in `analytics-operations.md`
  /// FACT: app-posthog-events. `source` is `CustomWordsImportBatch.sourceID`,
  /// a closed set of parser and adapter ids; counts only, never a word
  /// (`sentry-operations.md` RULE: telemetry-privacy-boundary). `$value` is
  /// the landed count, as on `contacts_imported`.
  public func customWordsImported(source: String, found: Int, imported: Int, skipped: Int) {
    let props: [String: Any] = [
      "source": source,
      "count_found": found,
      "count_imported": imported,
      "count_skipped": skipped,
      "$value": imported,
    ]
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "custom_words_imported",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: props.compactMapValues { $0 as? Int },
          doubleProps: [:],
          boolProps: [:]))
    #endif
    postHogLane.capture("custom_words_imported", properties: props)
  }

  /// Issue #445 launch-time telemetry, now emitted by the shared
  /// `KernelDictationDriver.ensureEngineWarm(reason: .launch)` (#879) when it
  /// drives the launch warm-up — `result` is one of "success",
  /// "already_loaded", "joined_in_flight", or "failed". Keeps continuity of the
  /// `launch.model_preload_completed` dashboard after the launch warm-up entry
  /// moved off `loadModelSilently`.
  public func launchModelPreloadCompleted(
    backend: String, result: String, durationMs: Int
  ) {
    postHogLane.capture(
      "launch.model_preload_completed",
      properties: [
        "backend": backend,
        "result": result,
        "duration_ms": durationMs,
        "$value": Double(durationMs) / 1000.0,
      ])
  }

  // MARK: - Cold-boot warm-up (#879)

  /// Cold-boot warm-up began for the active engine. `reason` tags the call site
  /// (launch / onboarding / engine_swap / cold_press / explicit_retry / after_download); `warmupInFlight` is true
  /// when a prior warm-up was already running and this call joined it. Privacy:
  /// timing/state only, no audio or text (telemetry-privacy boundary).
  /// #3546 §3.7 T1: `model` is the identity this warm-up was asked to load,
  /// `loaded: false`; nil (omitted) while that choice is still pending.
  public func coldStartWarmupStarted(
    engine: String, reason: String, warmupInFlight: Bool, model: ASRModelAttribution?
  ) {
    var properties: [String: Any] = [
      "engine": engine,
      "reason": reason,
      "warmup_in_flight": warmupInFlight,
    ]
    properties.addModelAttribution(model)
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "coldstart.warmup_started", stringProps: ["engine": engine, "reason": reason],
          boolProps: ["warmup_in_flight": warmupInFlight]
        ).withModelProperties(properties))
    #endif
    postHogLane.capture("coldstart.warmup_started", properties: properties)
  }

  /// Cold-boot warm-up reached `.ready`. `durationMs` is `ready_at − warmup_started_at`.
  /// #1275: `inferenceWarmupMs` is an optional property carrying the Whisper
  /// silent warm-up inference's own duration (nested inside `durationMs`, not
  /// additive) — absent/nil for Parakeet and for pre-#1275 rows. Query by
  /// presence; no consumer branches on magnitude.
  /// #1388: `installDurationMs` / `installSilenceMaxMs` record the CoreML
  /// install phase un-truncated (the removed 15s gate used to abort before
  /// the distribution was observable). Nil when no wedge guard covered the
  /// warm-up (Whisper, in-process debug) and for pre-#1388 rows. Query by
  /// presence, never `!= 0`.
  /// #3546 §3.7 T1: `model` is the identity published by this warm-up.
  public func coldStartWarmupCompleted(
    engine: String, reason: String, durationMs: Int, model: ASRModelAttribution?,
    inferenceWarmupMs: Int? = nil, installDurationMs: Int? = nil,
    installSilenceMaxMs: Int? = nil
  ) {
    var properties: [String: Any] = [
      "engine": engine,
      "reason": reason,
      "duration_ms": durationMs,
      "$value": Double(durationMs) / 1000.0,
    ]
    if let inferenceWarmupMs {
      properties["inference_warmup_ms"] = inferenceWarmupMs
    }
    if let installDurationMs {
      properties["install_duration_ms"] = installDurationMs
    }
    if let installSilenceMaxMs {
      properties["install_silence_max_ms"] = installSilenceMaxMs
    }
    properties.addModelAttribution(model)
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "coldstart.warmup_completed", stringProps: ["engine": engine, "reason": reason],
          intProps: properties.compactMapValues { $0 as? Int }
        ).withModelProperties(properties))
    #endif
    postHogLane.capture("coldstart.warmup_completed", properties: properties)
  }

  /// #1388: a warm-up ended because the user (or a cancelled surrounding task)
  /// chose to stop it — NOT a failure. Never pairs with
  /// `coldstart.warmup_failed` or `onboarding.step_blocked`; the population
  /// signal for how often users bail out of the install wait now that a
  /// Cancel control exists. Privacy: timing/state only.
  public func installCancelled(engine: String, reason: String, durationMs: Int) {
    postHogLane.capture(
      "install_cancelled",
      properties: [
        "engine": engine,
        "reason": reason,
        "duration_ms": durationMs,
        "$value": Double(durationMs) / 1000.0,
      ])
  }

  /// Cold-boot warm-up failed — the engine stays not-ready and the next press
  /// re-kicks it. `error` is `SentryBreadcrumb.structuredDescriptor` (`Domain#code`,
  /// #2965); before that release it was `String(describing:)`, which the sanitizer
  /// blanked on half the rows. Split any trend on `error` at that release.
  /// #3546 §3.7 T1: `model` is the identity this warm-up failed to load.
  public func coldStartWarmupFailed(
    engine: String, reason: String, error: String, model: ASRModelAttribution?
  ) {
    var properties: [String: Any] = [
      "engine": engine,
      "reason": reason,
      "error": error,
    ]
    properties.addModelAttribution(model)
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "coldstart.warmup_failed",
          stringProps: ["engine": engine, "reason": reason, "error": error]
        ).withModelProperties(properties))
    #endif
    postHogLane.capture("coldstart.warmup_failed", properties: properties)
  }

  /// A press landed on a not-yet-ready engine, so NO recording session was
  /// minted (no audio captured → none discarded). `warmupInFlight` distinguishes
  /// "joined an in-flight warm-up" from "kicked a fresh one." Pairs with the
  /// existing `launch.model_preload_completed`. Privacy: state only.
  /// #3546 §3.7 T1: `model` is the identity the blocked press was waiting on
  /// (`loaded: false`), nil while that choice is still pending.
  public func coldStartPressBlocked(
    asrBackend: String, warmupInFlight: Bool, model: ASRModelAttribution?
  ) {
    var properties: [String: Any] = [
      "asr_backend": asrBackend,
      "warmup_in_flight": warmupInFlight,
    ]
    properties.addModelAttribution(model)
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "coldstart.press_blocked", stringProps: ["asr_backend": asrBackend],
          boolProps: ["warmup_in_flight": warmupInFlight]
        ).withModelProperties(properties))
    #endif
    postHogLane.capture("coldstart.press_blocked", properties: properties)
  }

  // MARK: - Crash-recovery (#1063 PR2)
  //
  // Privacy: state/counts/buckets only — never transcript text, audio, or
  // filenames (telemetry-privacy boundary). Durations are bucketed, not exact.

  /// At least one recoverable orphan was found on launch, so recovery ran behind
  /// the blocking pill. `count` is how many leftover recordings will backfill.
  public func recoveryFound(count: Int) {
    postHogLane.capture("recovery.found", properties: ["count": count])
  }

  /// One leftover recording finished its recovery attempt. `outcome` is one of
  /// `recovered` / `discarded` / `failed` / `abandoned` / `deferred`. #1464:
  /// `reason` is the TYPED root cause; `failureClass` narrows a transcription-stage
  /// failure; `audioDecrypted` is emitted (true) ONLY once authenticated
  /// reconstruction returned non-empty samples — its ABSENCE is the "not
  /// reconstructed" signal, so it is NEVER emitted false; `campBCandidate` flags a
  /// failure on good audio (a possible transient hiccup). Durations are bucketed;
  /// `polishFellBack` is true when the recovered text landed raw.
  public func recoveryCompleted(
    outcome: String,
    reason: RecoveryTelemetryReason? = nil,
    failureClass: RecoveryFailureClass? = nil,
    audioDecrypted: Bool? = nil,
    campBCandidate: Bool? = nil,
    recoveredSeconds: Int? = nil,
    spoolSeconds: Int? = nil,
    polishFellBack: Bool? = nil,
    retryDisposition: RecoveryRetryDisposition? = nil
  ) {
    #if DEBUG
      // Mirror the PostHog property set below by exact production spelling so the
      // typed threading is unit-testable through `testEventHook` (#1464).
      var hookStringProps: [String: String] = ["outcome": outcome]
      if let reason { hookStringProps["reason"] = reason.rawValue }
      if let failureClass { hookStringProps["failure_class"] = failureClass.rawValue }
      if let retryDisposition { hookStringProps["retry_disposition"] = retryDisposition.rawValue }
      if let recoveredSeconds {
        hookStringProps["recovered_seconds_bucket"] = Self.recoverySecondsBucket(recoveredSeconds)
      }
      if let spoolSeconds {
        hookStringProps["spool_seconds_bucket"] = Self.recoverySecondsBucket(spoolSeconds)
      }
      var hookBoolProps: [String: Bool] = [:]
      if let audioDecrypted { hookBoolProps["audio_decrypted"] = audioDecrypted }
      if let campBCandidate { hookBoolProps["camp_b_candidate"] = campBCandidate }
      if let polishFellBack { hookBoolProps["polish_fell_back"] = polishFellBack }
      testEventHook?(
        CapturedTelemetryEvent(
          name: "recovery.completed", stringProps: hookStringProps, boolProps: hookBoolProps))
    #endif
    var properties: [String: Any] = ["outcome": outcome]
    if let reason { properties["reason"] = reason.rawValue }
    if let failureClass { properties["failure_class"] = failureClass.rawValue }
    if let retryDisposition { properties["retry_disposition"] = retryDisposition.rawValue }
    if let audioDecrypted { properties["audio_decrypted"] = audioDecrypted }
    if let campBCandidate { properties["camp_b_candidate"] = campBCandidate }
    if let recoveredSeconds {
      properties["recovered_seconds_bucket"] = Self.recoverySecondsBucket(recoveredSeconds)
    }
    if let spoolSeconds {
      properties["spool_seconds_bucket"] = Self.recoverySecondsBucket(spoolSeconds)
    }
    if let polishFellBack { properties["polish_fell_back"] = polishFellBack }
    postHogLane.capture("recovery.completed", properties: properties)
  }

  /// A record-press landed while recovery held the engine, so NO session was
  /// minted (the user saw the "recovering" pill). Mirrors `coldstart.press_blocked`.
  /// #1740: did the cleanup of a SPENT recovery attempt actually happen?
  ///
  /// After #1740 deletion is the only outcome for a spent attempt, so a
  /// regression that silently stopped deleting — or a deletion that reliably
  /// fails on real disks — would look exactly like healthy telemetry. This is
  /// the only signal that would show it.
  ///
  /// Deliberately NOT emitted for `durable_save`, which fires on every
  /// successful dictation and would swamp the signal for a path this change
  /// does not touch (founder Gate 2, 2026-07-29: "light telemetry"). Only the
  /// spent-attempt sources emit.
  ///
  /// Privacy: shape only — a source label, a component label, and a boolean.
  /// Never the recovery id, a path, or an error string.
  public func recoveryCleanup(source: String, component: String, succeeded: Bool) {
    postHogLane.capture(
      "recovery.cleanup",
      properties: [
        "source": source,
        "component": component,
        "succeeded": succeeded,
      ])
  }

  /// #1807: fires ONLY when `RecoveryCoordinator.destroySpoolAndKey`'s spool, key, or EXISTING
  /// marker delete throws. Event absence does not establish that #1807 is fixed — a
  /// `component=spool` failure means the spool-and-sidecar deletion operation threw; the audio may
  /// already have been removed before a sidecar-only failure. `component=marker` here is
  /// SPECIFICALLY the delete of an already-established marker (a low-severity cleanup miss, the
  /// evidence itself already exists) — never a failure to WRITE one; see
  /// `recoveryMarkerPersistenceFailed` for that (cloud review, PR #2717: the two failure modes
  /// have very different severity and were previously indistinguishable in telemetry).
  ///
  /// Privacy: shape only — component/source labels, a bucketed error domain, and a numeric error
  /// code. Never a path, description, `userInfo`, or recovery id.
  public func recoveryDeletionFailed(
    component: String, source: String, errorDomain: String, errorCode: Int
  ) {
    postHogLane.capture(
      "recovery.deletion_failed",
      properties: [
        "component": component,
        "source": source,
        "error_domain": errorDomain,
        "error_code": errorCode,
      ])
  }

  /// #1807 (cloud review, PR #2717): fires when `RecoveryCoordinator.beginDiscardMarkerPersistence`
  /// fails to ESTABLISH durable no-replay evidence for a session — the discard marker was never
  /// written (or an existing one could not be confirmed durable), not that an already-established
  /// one failed to be cleaned up (that is `recoveryDeletionFailed` with `component=marker`). This is
  /// the higher-severity case: without this evidence, a crash before the coordinator's own destroy
  /// path runs can leave the session's spool unmarked and eligible for replay on the next launch.
  ///
  /// Privacy: shape only — source label, a bucketed error domain, and a numeric error code. Never a
  /// path, description, `userInfo`, or recovery id.
  public func recoveryMarkerPersistenceFailed(
    source: String, errorDomain: String, errorCode: Int
  ) {
    postHogLane.capture(
      "recovery.marker_persistence_failed",
      properties: [
        "source": source,
        "error_domain": errorDomain,
        "error_code": errorCode,
      ])
  }

  public func recoveryPressBlocked(asrBackend: String) {
    postHogLane.capture(
      "recovery.press_blocked", properties: ["asr_backend": asrBackend])
  }

  /// #2787 — a dictation session ended while its vendor decode was still
  /// running, so the shared engine stays claimed as `abandonedDecode` until
  /// that call returns. One event per hold. Pairs with
  /// `abandonedDecodeHoldSettled`; a hold with no settle is a decode that
  /// never returned before the app quit — the fleet-level count of the #2787
  /// hang. `in_flight` is how many vendor calls were running at the time.
  public func abandonedDecodeHoldStarted(inFlight: Int) {
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "engine.abandoned_decode_hold_started", stringProps: [:],
          intProps: ["in_flight": inFlight]))
    #endif
    postHogLane.capture(
      "engine.abandoned_decode_hold_started", properties: ["in_flight": inFlight])
  }

  /// #2787 — the previous process died between "stop" and "text in hand".
  /// One event per orphaned checkpoint, on the launch that found it; the
  /// Sentry twin (`transcription_interrupted`) carries the same stage. `stage`
  /// is the bounded `TranscriptionStage` raw value; `stage_age_ms` is
  /// wall-clock elapsed from the last checkpoint to this launch, including
  /// downtime. It is not a measured hang duration.
  public func transcriptionInterruptedAtQuit(
    stage: String, backend: String, chunksScheduled: Int, stageAgeMs: Int,
    checkpointAppVersion: String, model: ASRModelAttribution?
  ) {
    var props: [String: Any] = [
      "stage": stage, "asr_backend": backend, "chunks_scheduled": chunksScheduled,
      "stage_age_ms": stageAgeMs, "checkpoint_app_version": checkpointAppVersion,
    ]
    // #3546 §3.7 T1: checkpoint-time attribution; absent for an older checkpoint.
    props.addModelAttribution(model)
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "transcription.interrupted_at_quit",
          stringProps: [
            "stage": stage, "asr_backend": backend, "checkpoint_app_version": checkpointAppVersion,
          ],
          intProps: ["chunks_scheduled": chunksScheduled, "stage_age_ms": stageAgeMs]
        ).withModelProperties(props))
    #endif
    postHogLane.capture("transcription.interrupted_at_quit", properties: props)
  }

  /// #2787 — the abandoned decode returned and the engine was released.
  /// `seconds` is how long it stayed held past the session's end; `$value`
  /// mirrors it in seconds (RULE: value-slot-carries-seconds-for-durations).
  public func abandonedDecodeHoldSettled(seconds: Double) {
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "engine.abandoned_decode_hold_settled", stringProps: [:], intProps: [:],
          doubleProps: ["held_seconds": seconds]))
    #endif
    postHogLane.capture(
      "engine.abandoned_decode_hold_settled",
      properties: ["held_seconds": seconds, "$value": seconds])
  }

  /// #1707 Phase 3 — pairs with `recoveryPressBlocked`: a press that was
  /// previously blocked went on to mint an active session. `waitSeconds` is
  /// the measured gap between the block and this later successful start,
  /// bucketed the same as every other recovery duration. Lets production
  /// telemetry measure whether the bounded-wait fix actually shrank real wait
  /// times, not just whether presses get blocked at all.
  public func recoveryPressUnblocked(asrBackend: String, waitSeconds: Int) {
    postHogLane.capture(
      "recovery.press_unblocked",
      properties: [
        "asr_backend": asrBackend,
        "wait_seconds_bucket": Self.recoverySecondsBucket(waitSeconds),
      ])
  }

  /// #1707 Phase 3 — an engine-mutating call site deferred its own mutation
  /// because `EngineRecoveryGate.tryBeginMutation()` returned `false` (recovery
  /// held the engine). Observability only, no behavior change: today these
  /// deferrals emit nothing, so a future regression reopening one of these
  /// races has no telemetry signal to catch it by. One shared event with a
  /// `site` property (e.g. `"startWarm"` / `"whisperUnload"` /
  /// `"parakeetUnload"` / `"pttPrewarm"` / `"benchmarkSuite"`), not five
  /// separate events.
  public func recoveryEngineActionDeferred(site: String) {
    postHogLane.capture(
      "recovery.engine_action_deferred", properties: ["site": site])
  }

  /// Coarse duration bucket (seconds) for recovery telemetry — keeps exact
  /// lengths off the wire while preserving short/medium/long signal.
  private static func recoverySecondsBucket(_ seconds: Int) -> String {
    switch seconds {
    case ..<10: return "0-10"
    case ..<30: return "10-30"
    case ..<60: return "30-60"
    case ..<180: return "60-180"
    case ..<600: return "180-600"
    default: return "600+"
    }
  }

  public func llmPolishCompleted(
    provider: String, model: String?,
    result: String, latencySeconds: Double,
    filterTripped: String? = nil,
    fellBackToRaw: Bool? = nil,
    fallbackReason: String? = nil,
    /// #1914: remoteness for a completed Ollama polish. Omitted when nil.
    /// `false` means the Ollama daemon did not report the model as remote; it
    /// must not double as the default for a non-Ollama provider. Failed and
    /// skipped events carry no equivalent field under the founder's
    /// 2026-08-03 tabling recorded in plan §3a.
    ollamaRemote: Bool? = nil,
    /// #4473: the frozen EG-1 size of the invocation (`full`/`mini`/`micro`); nil for every
    /// other provider. Present on `skipped` rows too.
    modelSize: String? = nil,
    /// #4473: the local engine's report on a delivered answer: `implementation_actual`
    /// (`envious_decode`/`llama_server`), and for the speculative engine the measured
    /// `draft_proposed_tokens`, `draft_accepted_tokens` and `emitted_tokens` of that request.
    /// Each omit-when-nil; a measured zero is emitted. nil unless an engine answered.
    localDecode: LocalDecodeStats? = nil,
    /// #5393 Faster polish: `served`, `not_served` or `refused` when this answer's polish asked
    /// for the provider's fast lane. Omit-when-nil: absent when the switch was off, the model has
    /// no fast mode, or the provider is not OpenAI or Claude.
    fastPolish: String? = nil,
    /// #5394: which OpenAI credential polished this text (`chatgpt_plan` / `api_key`).
    /// Omit-when-nil: absent for every other provider.
    openAIAuth: String? = nil,
    /// #3038: the validator guard that discarded the polish, and the slash/backslash token
    /// count Guard 4 measured on the deterministic text. Both omit-when-nil; a measured zero is
    /// emitted. Read `symbol_drop` over takes whose `symbol_tokens` is nonzero, never as "how
    /// often polish destroys a slash" (a take without a token in the deterministic text cannot
    /// observe one).
    validatorGuard: String? = nil,
    symbolTokens: Int? = nil,
    /// #1846: which dictation this event belongs to. Omit-when-nil.
    takeID: String? = nil,
    /// #3195: whether the Apple session prepared at key-up was used (`hit`), refused
    /// for a different assembly (`miss_key`) or absent (`none`). Omit-when-nil.
    afmPrewarm: String? = nil
  ) {
    var props: [String: Any] = [
      "provider": provider,
      "result": result,
      "latency_seconds": latencySeconds,  // #2980: Double
      "$value": latencySeconds,
    ]
    if let m = model { props["model"] = m }
    if let ft = filterTripped { props["filter_tripped"] = ft }
    if let fb = fellBackToRaw { props["fell_back_to_raw"] = fb }
    if let fr = fallbackReason { props["fallback_reason"] = fr }
    if let ollamaRemote { props["ollama_remote"] = ollamaRemote }
    if let modelSize { props["model_size"] = modelSize }
    if let localDecode {
      props["implementation_actual"] = localDecode.implementation
      if let n = localDecode.draftProposedTokens { props["draft_proposed_tokens"] = n }
      if let n = localDecode.draftAcceptedTokens { props["draft_accepted_tokens"] = n }
      if let n = localDecode.emittedTokens { props["emitted_tokens"] = n }
    }
    if let fastPolish { props["fast_polish"] = fastPolish }
    if let openAIAuth { props["openai_auth"] = openAIAuth }
    if let validatorGuard { props["polish_validator_guard"] = validatorGuard }
    if let symbolTokens { props["symbol_tokens"] = symbolTokens }
    if let takeID { props["take_id"] = takeID }
    if let afmPrewarm { props["afm_prewarm"] = afmPrewarm }
    #if DEBUG
      var stringProps: [String: String] = [
        "provider": provider, "result": result,
      ]
      // #3195: read BACK OUT of `props`, like `take_id`.
      if let emitted = props["afm_prewarm"] as? String { stringProps["afm_prewarm"] = emitted }
      if let m = model { stringProps["model"] = m }
      if let ft = filterTripped { stringProps["filter_tripped"] = ft }
      if let fr = fallbackReason { stringProps["fallback_reason"] = fr }
      // #1846: read BACK OUT of the emitted payload so the test observes what
      // PostHog receives, not a parallel copy.
      if let takeID = props["take_id"] as? String { stringProps["take_id"] = takeID }
      var boolProps: [String: Bool] = [:]
      if let fb = fellBackToRaw { boolProps["fell_back_to_raw"] = fb }
      // #1914: read BACK OUT of `props`, like `take_id` above, so a test that
      // sees `ollama_remote` is seeing what PostHog receives. Reading the
      // PARAMETER instead would keep passing if the `props` write were deleted,
      // which is exactly the mutation this hook has to be able to fail.
      if let emitted = props["ollama_remote"] as? Bool { boolProps["ollama_remote"] = emitted }
      // #3038: read BACK OUT of `props`, same reason as `ollama_remote`.
      if let emitted = props["polish_validator_guard"] as? String {
        stringProps["polish_validator_guard"] = emitted
      }
      // #4473: read BACK OUT of `props`, same reason.
      for key in ["model_size", "implementation_actual", "fast_polish", "openai_auth"] {
        if let emitted = props[key] as? String { stringProps[key] = emitted }
      }
      testEventHook?(
        CapturedTelemetryEvent(
          name: "llm.polish_completed",
          stringProps: stringProps,
          // #3038: `symbol_tokens` travels as an Int; the seam keeps its shape.
          intProps: props.compactMapValues { $0 as? Int },
          doubleProps: props.compactMapValues { $0 as? Double },
          boolProps: boolProps))
    #endif
    postHogLane.capture("llm.polish_completed", properties: props)
  }

  /// AI polish produced no accepted output under an explicit skip contract
  /// (#1055, #1271, #1305, #1448). Includes pre-attempt bypasses (too-short,
  /// context-window preflight, EG-1/Ollama not-ready) and post-generation
  /// rejection (output-language drift). Distinct from `llm.polish_completed`
  /// (an output was accepted) and from a surfaced attempted failure recorded
  /// by `llm.polish_failed`. `reason` is a `PolishSkipReason.telemetryTag` —
  /// a closed, content-free set (`EnviousWisprPipeline`).
  /// `modelSize` (#4473): the invocation's frozen EG-1 size; omitted for every other provider.
  public func polishSkipped(
    provider: String, reason: String, takeID: String? = nil, modelSize: String? = nil
  ) {
    var props: [String: Any] = [
      "provider": provider,
      "skip_reason": reason,
    ]
    if let takeID { props["take_id"] = takeID }
    if let modelSize { props["model_size"] = modelSize }
    #if DEBUG
      // #1846: derived from the emitted payload, never a parallel dictionary.
      testEventHook?(
        CapturedTelemetryEvent(
          name: "llm.polish_skipped",
          stringProps: props.compactMapValues { $0 as? String },
          boolProps: props.compactMapValues { $0 as? Bool }))
    #endif
    postHogLane.capture("llm.polish_skipped", properties: props)
  }

  /// #1446: AI polish was ATTEMPTED and threw. Disjoint from
  /// `llm.polish_completed` (an output was accepted) and `llm.polish_skipped`
  /// (no polish output was accepted under an explicit skip contract). Together
  /// these events partition instrumented live polish outcomes.
  ///
  /// Fires for EVERY live attempted-polish failure, whether or not the reason also
  /// earns an alerting Sentry error. That makes this the durable, complete record
  /// of the failure rate: no Sentry-union query is needed to compute it. Crash
  /// recovery deliberately emits nothing (a live-only metric, #945).
  ///
  /// `reason` is a `PolishFailureReason.telemetryTag` — a closed, content-free set.
  /// `model` is catalog metadata, matching what `llm.polish_completed` already
  /// sends. No transcript, prompt, provider error body, key, or endpoint URL.
  public func polishFailed(
    provider: String, model: String, reason: String, isTimeout: Bool, takeID: String? = nil,
    /// #4473: the invocation's frozen EG-1 size; omitted for every other provider.
    modelSize: String? = nil,
    /// #5394: `chatgpt_plan` or `api_key` for OpenAI; omitted for every other provider.
    openAIAuth: String? = nil
  ) {
    var props: [String: Any] = [
      "provider": provider,
      "model": model,
      "reason": reason,
      "is_timeout": isTimeout,
    ]
    if let takeID { props["take_id"] = takeID }
    if let modelSize { props["model_size"] = modelSize }
    if let openAIAuth { props["openai_auth"] = openAIAuth }
    #if DEBUG
      // #1846: derived from the emitted payload, never a parallel dictionary.
      testEventHook?(
        CapturedTelemetryEvent(
          name: "llm.polish_failed",
          stringProps: props.compactMapValues { $0 as? String },
          boolProps: props.compactMapValues { $0 as? Bool }))
    #endif
    postHogLane.capture("llm.polish_failed", properties: props)
  }

  /// #1271: EG-1 native model download funnel + health transitions. Content-
  /// free by construction: model identity comes from OUR manifest, reasons
  /// are a closed string set, and no transcript or prompt content exists on
  /// this path. `eg1.health_changed` emits colour changes and unsuppressed
  /// same-colour reason changes, never the first resolved value at launch.
  /// `LocalPolishRuntime.health.didSet` owns suppression (#2966); `reason` names the
  /// new cause.
  public func egOneDownloadEvent(name: String, properties: [String: String]) {
    let event = "eg1.\(name)"
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(name: event, stringProps: properties, boolProps: [:]))
    #endif
    postHogLane.capture(event, properties: properties)
  }

  /// One rare row per accepted owned-process failure, independent of current provider selection.
  /// #3988: `stopKind` (`outside` | `crash`) and `memoryPressure` (`normal` | `warning` |
  /// `critical` | `unknown`) ride on server rows only; older builds send neither, which a
  /// reader treats as unknown, never as a crash.
  public func childProcessFailed(
    _ failure: ChildProcessFailure, stopKind: String? = nil, memoryPressure: String? = nil
  ) {
    guard ObservabilityBootstrap.lifecycle.isPostHogRunning else { return }
    let stringProperties = Self.childProcessFailedStrings(
      failure, stopKind: stopKind, memoryPressure: memoryPressure)
    var properties: [String: Any] = stringProperties
    for (key, value) in failure.integerProperties { properties[key] = value }
    #if DEBUG
      testEventHook?(CapturedTelemetryEvent(
        name: "eg1.child_process_failed", stringProps: stringProperties,
        intProps: failure.integerProperties))
    #endif
    postHogLane.capture("eg1.child_process_failed", properties: properties)
  }

  /// The string half of `eg1.child_process_failed`: the failure's own facts plus the two
  /// #3988 fields when given. One builder, so the row and its test read the same thing.
  static func childProcessFailedStrings(
    _ failure: ChildProcessFailure, stopKind: String?, memoryPressure: String?
  ) -> [String: String] {
    var strings = failure.stringProperties
    if let stopKind { strings["stop_kind"] = stopKind }
    if let memoryPressure { strings["memory_pressure"] = memoryPressure }
    return strings
  }

  /// #2123: which preview engine ran, and how far it got.
  ///
  /// NOT "whether it produced anything" — `started` proves a session opened, not
  /// that any words reached the pill. A heard-nothing signal would be a different
  /// event with a different meaning.
  ///
  /// **Two properties on every row, and the bound is deliberate.** Settings telemetry
  /// already reports whether the preview is switched ON; it cannot say which
  /// engine that adoption runs on, which is the question that decides whether
  /// shipping the optional Universal download was worth it. A refusal REASON was drafted as a
  /// third property and cut: the reasons are a closed set today but they name
  /// language and streaming state, and this event fires once per recording, so
  /// it is the wrong place to start describing what a user was doing.
  ///
  /// Never a language, a model path, preview text, or any dictated content —
  /// `sentry-operations.md` RULE: telemetry-privacy-boundary. The shape crosses
  /// the network; what was said never does.
  ///
  /// #4937: a failed row adds a closed `error_domain` and a code. (#5167 removed `unclaimed`:
  /// previews never take Apple's locale claim now, so every session would carry it.)
  public func livePreviewOutcome(
    engine: String, outcome: String, error: (any Error)? = nil
  ) {
    let event = "live_preview.outcome"
    var properties: [String: Any] = ["engine": engine, "outcome": outcome]
    if let error {
      properties["error_domain"] = Self.livePreviewErrorDomain(error)
      properties["error_code"] = (error as NSError).code
    }
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: event, stringProps: properties.compactMapValues { $0 as? String },
          intProps: properties.compactMapValues { $0 as? Int },
          boolProps: properties.compactMapValues { $0 as? Bool }))
    #endif
    postHogLane.capture(event, properties: properties)
  }

  /// #5140: one Live Preview language download ended. `surface` is `dictation` or `meeting`;
  /// `language` is the Apple locale tag the user picked from Apple's own list (founder-approved,
  /// Gate 1 2026-11-30); `outcome` is `PackInstallOutcome`'s closed set. Counts appear only on
  /// exits that read them; a failed row adds the closed `error_domain` and an Int code, never the
  /// error's message.
  public func livePreviewPackInstall(
    surface: String, language: String, outcome: String, keptCount: Int?, keptLimit: Int?,
    error: (any Error)?
  ) {
    let event = "live_preview.pack_install"
    // A download that was admitted may have put the language back on the Mac (Apple can land
    // files and still throw), so a later absence may be a new loss: report it again. Admitted
    // rows are exactly the ones with counts; a refusal at admission touched nothing on disk.
    if keptCount != nil { livePreviewMissingBudget.rearm(tag: language) }
    var properties: [String: Any] = ["surface": surface, "language": language, "outcome": outcome]
    if let keptCount { properties["kept_count"] = keptCount }
    if let keptLimit { properties["kept_limit"] = keptLimit }
    if let error {
      properties["error_domain"] = Self.livePreviewErrorDomain(error)
      properties["error_code"] = (error as NSError).code
    }
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: event, stringProps: properties.compactMapValues { $0 as? String },
          intProps: properties.compactMapValues { $0 as? Int }))
      testRawPropertiesHook?(event, properties)
    #endif
    postHogLane.capture(event, properties: properties)
  }

  /// #5140: one sheet read's complete list of kept languages absent from both Apple module lists.
  /// A kept language not in it is on the Mac again, so its next absence is a new loss.
  public func livePreviewPacksObservedMissing(_ tags: [String], keptCount: Int, keptLimit: Int) {
    livePreviewMissingBudget.keepOnly(missing: Set(tags))
    for tag in tags {
      livePreviewPackMissing(language: tag, keptCount: keptCount, keptLimit: keptLimit)
    }
  }

  /// #5140: a fresh dictation language sheet visit found a language the user keeps absent from
  /// both Apple module lists (an empty Apple read can produce the same result).
  /// At most once per absence per language per app run while usage capture runs: re-armed when a
  /// sheet read sees it present or an admitted download of it ends (`LivePreviewMissingBudget`).
  public func livePreviewPackMissing(language: String, keptCount: Int, keptLimit: Int) {
    guard livePreviewMissingBudget.admit(
      tag: language, captureAvailable: ObservabilityBootstrap.isUsageCaptureRunning
    ) else { return }
    let event = "live_preview.pack_missing"
    let properties: [String: Any] = [
      "language": language, "kept_count": keptCount, "kept_limit": keptLimit,
    ]
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: event, stringProps: properties.compactMapValues { $0 as? String },
          intProps: properties.compactMapValues { $0 as? Int }))
    #endif
    postHogLane.capture(event, properties: properties)
  }

  /// `preview` is our own error types: Swift's bridged case number, payload cases first, then the
  /// rest in source order, so read it against that app version.
  private static func livePreviewErrorDomain(_ error: any Error) -> String {
    if error is CancellationError { return "cancelled" }
    switch (error as NSError).domain {
    case "SFSpeechErrorDomain": return "speech"
    case NSCocoaErrorDomain: return "cocoa"
    case "kLSRErrorDomain": return "lsr"
    case let domain where domain.hasPrefix("EnviousWispr"): return "preview"
    default: return "other"
    }
  }

  /// #3546 §3.7 T2: one Parakeet Ultra upgrade transition (closed `outcome` vocabulary:
  /// activated, load_failed, deferred_disk, declined, resumed, refetch, exhausted,
  /// cleanup_failed). The caller owns deduplication. Content-free: model names and the
  /// revision come from our bundled manifest. `loadMs` and `$value` (seconds) appear only
  /// on load outcomes the coordinator timed; `priorModel` only on load outcomes;
  /// `fallback` only on `load_failed`; `attempts` only where the coordinator read it;
  /// `firstActivation` only on `activated`. `activationTrigger` (A3) only on load outcomes:
  /// `selection_point` (launch, or a switch into Parakeet) or `background_admission` (the
  /// in-session switch after Ultra downloaded).
  public func parakeetUpgradeActivation(
    targetModel: String, targetRevision: String?, priorModel: String?, outcome: String,
    fallback: String?, attempts: Int?, loadMs: Int?, firstActivation: Bool?,
    activationTrigger: String? = nil
  ) {
    var properties: [String: Any] = [
      "target_model": targetModel,
      "outcome": outcome,
    ]
    if let targetRevision { properties["target_revision"] = targetRevision }
    if let priorModel { properties["prior_model"] = priorModel }
    if let fallback { properties["fallback"] = fallback }
    if let attempts { properties["attempts"] = attempts }
    if let loadMs {
      properties["load_ms"] = loadMs
      properties["$value"] = Double(loadMs) / 1000.0
    }
    if let firstActivation { properties["first_activation"] = firstActivation }
    if let activationTrigger { properties["activation_trigger"] = activationTrigger }
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "parakeet_upgrade.activation",
          stringProps: properties.compactMapValues { $0 as? String },
          intProps: properties.compactMapValues { $0 as? Int },
          doubleProps: properties.compactMapValues { $0 as? Double },
          boolProps: properties.compactMapValues { $0 as? Bool }))
    #endif
    postHogLane.capture("parakeet_upgrade.activation", properties: properties)
  }

  /// #1348 Phase 2: owned model-delivery funnel (`model_delivery.*`, D3
  /// schema). Content-free by construction: identity fields come from OUR
  /// bundled manifest, reasons/details are closed string sets, and no user
  /// content exists on this path (EG-1 bridge precedent).
  ///
  /// `intProperties` (#5266) are sent as numbers; a key in both maps keeps
  /// the number.
  public func modelDeliveryEvent(
    name: String, properties: [String: String], intProperties: [String: Int] = [:]
  ) {
    let event = "model_delivery.\(name)"
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: event, stringProps: properties, intProps: intProperties, boolProps: [:]))
    #endif
    var payload: [String: Any] = properties
    for (key, value) in intProperties { payload[key] = value }
    postHogLane.capture(event, properties: payload)
  }

  /// #2060: `$value` carries the latency in SECONDS, matching every other
  /// duration-bearing emitter here. It used to carry raw milliseconds, so a
  /// chart placing paste next to `llm.polish_completed` read paste as ~60x
  /// SLOWER than AI polish when it is in fact ~16x faster. `latency_ms` keeps
  /// the raw millisecond value, so `$value` is a pure aggregation mirror and
  /// converting it loses nothing.
  /// How many copies of one dictation landed (#2652).
  ///
  /// A SEPARATE event rather than a field on `dictation.completed`, because the verdict is only
  /// available after a settle window that `dictation.completed` must not wait for — delaying an
  /// existing latency metric to carry a new one would corrupt it, and a stalled probe would cost
  /// us an otherwise valid completion. Joined on `take_id`. **Either arrival order is permitted;
  /// no query may assume one.**
  ///
  /// **Lengths never leave the Mac.** The arithmetic runs locally and only its verdict is sent.
  /// Field counts describe the size of whatever document the user is working in, which has nothing
  /// to do with dictation, so shipping one would widen exposure beyond
  /// `dictation.completed.asr_char_count`, which describes only dictated output.
  ///
  /// Machine characteristics are deliberately NOT repeated here: `app.launched` already carries
  /// `os_version` and `device_model`, joinable by `distinct_id`. Repeating them per delivery would
  /// put more on the wire to answer a question the existing join already answers.
  ///
  /// A MISSING event is a fourth state and must never be read as one copy.
  public func pasteCopiesObserved(
    takeID: String,
    copiesEstimate: String,
    status: String,
    detectorVersion: Int,
    settleMs: Int,
    tier: String,
    targetApp: String?,
    tier1ReachedSetter: Bool
  ) {
    guard !takeID.isEmpty else { return }
    var props: [String: Any] = [
      "take_id": takeID,
      "copies_estimate": copiesEstimate,
      "status": status,
      "detector_version": detectorVersion,
      "settle_ms": settleMs,
      "tier": tier,
      "tier1_reached_setter": tier1ReachedSetter,
    ]
    if let targetApp { props["target_app"] = targetApp }
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "paste.copies_observed",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: props.compactMapValues { $0 as? Int },
          doubleProps: props.compactMapValues { $0 as? Double },
          boolProps: props.compactMapValues { $0 as? Bool }
        ))
    #endif
    postHogLane.capture("paste.copies_observed", properties: props)
  }

  /// #2777. The terminal circuit breaker TRIPPED, reported from the trip site.
  ///
  /// Until this event a trip was only inferable from `dictation.completed`'s
  /// `caret_context`: `terminal_deadline` on the take that tripped, then
  /// `terminal_breaker_open` on every take after it. That inference cannot count
  /// trips — one production user carried 1,647 `terminal_breaker_open` rows over
  /// 25 days with no `terminal_deadline` at all, and nothing in the data could say
  /// whether the breaker tripped once or on every launch. One row per trip closes
  /// that: `step` is which labelled read spent the budget, `phase` is `recheck`
  /// when it happened at the commit boundary and absent during the initial
  /// resolution, and `already_open` is true when the same terminal tripped again.
  ///
  /// `step` is the closed set of `TerminalResolutionBudget.step` labels, and
  /// every site that charges the budget is one of these (cloud review of the
  /// #2777 PR asked for the whole set, not just the resolver's labels):
  /// `scan` (the process sweep), `focused`, `role`, `count`, `range`,
  /// `range_read`, `browser_address_bar` (the caret reads in
  /// `PasteService.caretDerivedContext`) and `screen` (the terminal screen
  /// read). Adding a label is adding a value here. Names and shapes only, never
  /// screen text.
  package func terminalBreakerTripped(_ trip: TerminalBreakerTrip) {
    var props: [String: Any] = ["already_open": trip.wasAlreadyOpen]
    if let step = trip.exhaustedStep { props["step"] = step }
    if let phase = trip.phase { props["phase"] = phase }
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "terminal_breaker.tripped",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: [:],
          doubleProps: [:],
          boolProps: props.compactMapValues { $0 as? Bool }
        ))
    #endif
    postHogLane.capture("terminal_breaker.tripped", properties: props)
  }

  /// ASR facts folded onto `dictation.completed` (#2958 phase 2; they were the
  /// `asr.completed` row until `telemetry_policy_version` 2). Same reason for
  /// the shape as `PasteInsertionTelemetry` below: one owner, one test surface.
  ///
  /// Key names are the ones the retired row used, except `cold_start` and
  /// `char_count`, which take the `asr_` prefix on the shared row. Field
  /// provenance: #950 tail-trim + tail-preserve (`tail_*`), #1232/#1236
  /// tail-clip classifier (`tail_clip_class`, `capture_tail_*`,
  /// `asr_last_token_*`), #1309 effective-path streaming (`streaming_*`,
  /// `final_path`). Numbers, booleans and closed-set names only; never audio
  /// or text (`sentry-operations.md` RULE: telemetry-privacy-boundary).
  public struct AsrCompletionTelemetry: Sendable {
    public let coldStart: Bool
    public let charCount: Int
    /// `tailDroppedMs` always set (incl. 0) when eligible so the denominator
    /// holds; `tailHadEnergy` only when a tail was actually dropped.
    public let tailDroppedMs: Int?
    public let tailHadEnergy: Bool?
    /// `usedTailPreservation` nil = ineligible / false = eligible-not-preserved
    /// / true = recovered; `recoveredTailMs` = ms appended back.
    public let usedTailPreservation: Bool?
    public let recoveredTailMs: Int?
    public let tailVoicedFraction: Double?
    public let tailRefusedReason: String?
    /// asr_complete / suspected_asr_drop / unknown.
    public let tailClipClass: String?
    public let captureTrailingSilenceMs: Int?
    public let captureTail200Rms: Double?
    public let captureTail200Peak: Double?
    public let asrInputDurationMs: Int?
    public let asrLastTokenEndMs: Int?
    public let asrLastTokenGapMs: Int?
    public let asrChunked: Bool?
    /// Whisper only. `streamingRequested` = the kernel's capability-gate
    /// decision; `streamingEffective` = a streaming flush delivered the
    /// transcript; `streamingDegradeReason` = none / disabled / auto_language /
    /// model_not_ready / flush_empty / flush_throw; `streamingFinalPath` =
    /// streaming_flush / clean_batch / fallback_batch / failed.
    public let streamingRequested: Bool?
    public let streamingEffective: Bool?
    public let streamingDegradeReason: String?
    public let streamingFinalPath: String?
    public let streamingDecodeCount: Int?
    public let whisperSilentTailDropped: Int?
    public let streamingCoveredSec: Double?
    public let tailDecodeSec: Double?
    public let maxUnconfirmedWindowSec: Double?
    public let stopWhileDecodeInFlight: Bool?

    public init(
      coldStart: Bool, charCount: Int,
      tailDroppedMs: Int? = nil, tailHadEnergy: Bool? = nil,
      usedTailPreservation: Bool? = nil, recoveredTailMs: Int? = nil,
      tailVoicedFraction: Double? = nil, tailRefusedReason: String? = nil,
      tailClipClass: String? = nil, captureTrailingSilenceMs: Int? = nil,
      captureTail200Rms: Double? = nil, captureTail200Peak: Double? = nil,
      asrInputDurationMs: Int? = nil, asrLastTokenEndMs: Int? = nil,
      asrLastTokenGapMs: Int? = nil, asrChunked: Bool? = nil,
      streamingRequested: Bool? = nil, streamingEffective: Bool? = nil,
      streamingDegradeReason: String? = nil, streamingFinalPath: String? = nil,
      streamingDecodeCount: Int? = nil, whisperSilentTailDropped: Int? = nil,
      streamingCoveredSec: Double? = nil,
      tailDecodeSec: Double? = nil, maxUnconfirmedWindowSec: Double? = nil,
      stopWhileDecodeInFlight: Bool? = nil
    ) {
      self.coldStart = coldStart
      self.charCount = charCount
      self.tailDroppedMs = tailDroppedMs
      self.tailHadEnergy = tailHadEnergy
      self.usedTailPreservation = usedTailPreservation
      self.recoveredTailMs = recoveredTailMs
      self.tailVoicedFraction = tailVoicedFraction
      self.tailRefusedReason = tailRefusedReason
      self.tailClipClass = tailClipClass
      self.captureTrailingSilenceMs = captureTrailingSilenceMs
      self.captureTail200Rms = captureTail200Rms
      self.captureTail200Peak = captureTail200Peak
      self.asrInputDurationMs = asrInputDurationMs
      self.asrLastTokenEndMs = asrLastTokenEndMs
      self.asrLastTokenGapMs = asrLastTokenGapMs
      self.asrChunked = asrChunked
      self.streamingRequested = streamingRequested
      self.streamingEffective = streamingEffective
      self.streamingDegradeReason = streamingDegradeReason
      self.streamingFinalPath = streamingFinalPath
      self.streamingDecodeCount = streamingDecodeCount
      self.whisperSilentTailDropped = whisperSilentTailDropped
      self.streamingCoveredSec = streamingCoveredSec
      self.tailDecodeSec = tailDecodeSec
      self.maxUnconfirmedWindowSec = maxUnconfirmedWindowSec
      self.stopWhileDecodeInFlight = stopWhileDecodeInFlight
    }

    /// Absent facts are OMITTED, never sent as a placeholder.
    public var properties: [String: Any] {
      var out: [String: Any] = [
        "asr_cold_start": coldStart,
        "asr_char_count": charCount,
      ]
      if let tailDroppedMs { out["tail_dropped_ms"] = tailDroppedMs }
      if let tailHadEnergy { out["tail_had_energy"] = tailHadEnergy }
      if let usedTailPreservation { out["tail_preserved"] = usedTailPreservation }
      if let recoveredTailMs { out["tail_preserved_ms"] = recoveredTailMs }
      if let tailVoicedFraction { out["tail_voiced_fraction"] = tailVoicedFraction }
      if let tailRefusedReason { out["tail_refused_reason"] = tailRefusedReason }
      if let tailClipClass { out["tail_clip_class"] = tailClipClass }
      if let captureTrailingSilenceMs {
        out["capture_trailing_silence_ms"] = captureTrailingSilenceMs
      }
      if let captureTail200Rms { out["capture_tail_200_rms"] = captureTail200Rms }
      if let captureTail200Peak { out["capture_tail_200_peak"] = captureTail200Peak }
      if let asrInputDurationMs { out["asr_input_duration_ms"] = asrInputDurationMs }
      if let asrLastTokenEndMs { out["asr_last_token_end_ms"] = asrLastTokenEndMs }
      if let asrLastTokenGapMs { out["asr_last_token_gap_ms"] = asrLastTokenGapMs }
      if let asrChunked { out["asr_chunked"] = asrChunked }
      if let streamingRequested { out["streaming_requested"] = streamingRequested }
      if let streamingEffective { out["streaming_effective"] = streamingEffective }
      if let streamingDegradeReason { out["streaming_degrade_reason"] = streamingDegradeReason }
      if let streamingFinalPath { out["final_path"] = streamingFinalPath }
      if let streamingDecodeCount { out["streaming_decode_count"] = streamingDecodeCount }
      // #3801: count only, never text; nil omits the key, 0 stays present.
      if let whisperSilentTailDropped { out["whisper_silent_tail_dropped"] = whisperSilentTailDropped }
      if let streamingCoveredSec { out["streaming_covered_sec"] = streamingCoveredSec }
      if let tailDecodeSec { out["tail_decode_sec"] = tailDecodeSec }
      if let maxUnconfirmedWindowSec {
        out["max_unconfirmed_window_sec"] = maxUnconfirmedWindowSec
      }
      if let stopWhileDecodeInFlight {
        out["stop_while_decode_in_flight"] = stopWhileDecodeInFlight
      }
      return out
    }
  }

  /// Cursor-aware insertion fields for `dictation.completed` (#1785, extended
  /// #1921, #1980; on `paste.completed` until #2958 phase 2 folded that row).
  ///
  /// A separate value rather than individual parameters so the projection has
  /// one owner and one test surface: the row is emitted from a metrics
  /// projection, and loose optionals threaded through it is how one of them
  /// eventually gets dropped without any test noticing. #1921 and #1980 each
  /// added two of them, which is exactly the growth this shape was chosen to
  /// absorb.
  ///
  /// Every field is a shape or a closed-set name. `repairRules` carries reasons
  /// (`case_skipped:protected_word`) and never the word a reason applied to,
  /// which is what keeps a wrong-case report answerable without user text
  /// (`sentry-operations.md` RULE: telemetry-privacy-boundary).
  public struct PasteInsertionTelemetry: Sendable {
    public let smartInsertionEnabled: Bool?
    public let caretContextOutcome: String?
    /// #1980. `caretCaptureRetried` true means the delivery-time retry was
    /// ATTEMPTED, independent of success — combine with `caretContextOutcome`
    /// to distinguish "retried and still nothing" from "retried and
    /// recovered". `caretCaptureRetryMs` is present only when a retry ran.
    public let caretCaptureRetried: Bool?
    public let caretCaptureRetryMs: Double?
    public let repairRules: String?
    /// #5556: a `ScreenReader.Outcome` name and yes or no. Never an app, a site or a word.
    public let screenRead: String?
    public let emailLayoutApplied: Bool?
    /// #5556: counts, and a `ScreenNameEdits.Check` name. Never a name, a word or an app.
    public let screenFileNames: Int?
    public let screenCodeNames: Int?
    public let screenCodeNameCheck: String?
    public let screenNames: Int?
    public let screenNameCheck: String?
    public let payloadKind: String?
    /// #1332. Why the Tier 1 route declined, and the settability pair. Both
    /// omit-when-nil, so every prior shape is unchanged.
    public let axDeclineReason: String?
    public let axSettability: String?
    /// #1921. Why the language question got its answer, and how confident. A
    /// closed category and a band, never a language code or a raw score — this
    /// says how the gate behaved without shipping what language each user
    /// speaks.
    public let languageResolutionSource: String?
    public let languageConfidenceBucket: String?
    /// #1946. Typed fields, never a joined timing string: PostHog can aggregate
    /// numbers and cannot aggregate substrings. Present only on a deadline miss.
    public let casingDeadlinePhase: String?
    public let casingLanguageMs: Double?
    public let casingOracleFetchMs: Double?
    public let casingRepairMs: Double?
    public let casingOracleClosure: String?
    public let casingOracleInflightMs: Double?
    public let casingOracleClosuresCompleted: Int?
    public let casingOracleClosureMaxMs: Double?

    public init(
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
      payloadKind: String? = nil,
      axDeclineReason: String? = nil,
      axSettability: String? = nil,
      languageResolutionSource: String? = nil,
      languageConfidenceBucket: String? = nil,
      casingDeadlinePhase: String? = nil,
      casingLanguageMs: Double? = nil,
      casingOracleFetchMs: Double? = nil,
      casingRepairMs: Double? = nil,
      casingOracleClosure: String? = nil,
      casingOracleInflightMs: Double? = nil,
      casingOracleClosuresCompleted: Int? = nil,
      casingOracleClosureMaxMs: Double? = nil
    ) {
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
      self.payloadKind = payloadKind
      self.axDeclineReason = axDeclineReason
      self.axSettability = axSettability
      self.languageResolutionSource = languageResolutionSource
      self.languageConfidenceBucket = languageConfidenceBucket
      self.casingDeadlinePhase = casingDeadlinePhase
      self.casingLanguageMs = casingLanguageMs
      self.casingOracleFetchMs = casingOracleFetchMs
      self.casingRepairMs = casingRepairMs
      self.casingOracleClosure = casingOracleClosure
      self.casingOracleInflightMs = casingOracleInflightMs
      self.casingOracleClosuresCompleted = casingOracleClosuresCompleted
      self.casingOracleClosureMaxMs = casingOracleClosureMaxMs
    }

    /// Absent facts are OMITTED rather than sent as a placeholder, so a
    /// dictation from before this feature and one where the feature genuinely
    /// had nothing to say cannot be told apart in the data by accident.
    public var properties: [String: Any] {
      var out: [String: Any] = [:]
      if let smartInsertionEnabled { out["smart_insertion"] = smartInsertionEnabled }
      if let caretContextOutcome { out["caret_context"] = caretContextOutcome }
      if let caretCaptureRetried { out["caret_capture_retried"] = caretCaptureRetried }
      if let caretCaptureRetryMs { out["caret_capture_retry_ms"] = caretCaptureRetryMs }
      if let repairRules { out["repair_rules"] = repairRules }
      if let screenRead { out["screen_read"] = screenRead }
      if let emailLayoutApplied { out["email_layout_applied"] = emailLayoutApplied }
      if let screenFileNames { out["screen_file_names_applied"] = screenFileNames }
      if let screenCodeNames { out["screen_code_names_applied"] = screenCodeNames }
      if let screenCodeNameCheck { out["screen_code_name_check"] = screenCodeNameCheck }
      if let screenNames { out["screen_names_applied"] = screenNames }
      if let screenNameCheck { out["screen_name_check"] = screenNameCheck }
      if let payloadKind { out["payload_kind"] = payloadKind }
      if let axDeclineReason { out["ax_decline_reason"] = axDeclineReason }
      if let axSettability { out["ax_settability"] = axSettability }
      if let languageResolutionSource {
        out["language_resolution_source"] = languageResolutionSource
      }
      if let languageConfidenceBucket {
        out["language_confidence_bucket"] = languageConfidenceBucket
      }
      if let casingDeadlinePhase { out["casing_deadline_phase"] = casingDeadlinePhase }
      if let casingLanguageMs { out["casing_language_ms"] = casingLanguageMs }
      if let casingOracleFetchMs { out["casing_oracle_fetch_ms"] = casingOracleFetchMs }
      if let casingRepairMs { out["casing_repair_ms"] = casingRepairMs }
      if let casingOracleClosure { out["casing_oracle_closure"] = casingOracleClosure }
      if let casingOracleInflightMs { out["casing_oracle_inflight_ms"] = casingOracleInflightMs }
      if let casingOracleClosuresCompleted {
        out["casing_oracle_closures_completed"] = casingOracleClosuresCompleted
      }
      if let casingOracleClosureMaxMs {
        out["casing_oracle_closure_max_ms"] = casingOracleClosureMaxMs
      }
      return out
    }
  }

  // MARK: - Input resolution (#1714)

  /// Cold-attempt diagnostic only. Never use this event as the denominator for
  /// dictation.completed or pipeline.failed rates because one cold prepare may
  /// serve many warm dictations.
  ///
  /// One event per COLD prepare, including ordinary system-default attempts, so
  /// the population is complete rather than branch-selected. Warm reuse emits
  /// nothing.
  public func audioInputResolution(
    defaultPresent: Bool?,
    enumerationOutcome: String?,
    inputDeviceCount: Int?,
    eligibleDeviceCount: Int?,
    inputResolutionSource: String?,
    selectedTransport: String?,
    skippedDefaultTransport: String? = nil,
    bindOutcome: String?,
    prepareOutcome: String,
    prepareFailedStep: String? = nil,
    prepareFailedOSStatus: Int? = nil,
    prepareFailedOSStatusFourCC: String? = nil
  ) {
    // #1851: ONE builder produces the whole outgoing property list. The PostHog
    // capture below sends exactly this dictionary, and the DEBUG hook is read
    // back from the same dictionary, so the shape a test reads is the shape
    // that leaves the Mac.
    let props = Self.inputResolutionProperties(
      defaultPresent: defaultPresent, enumerationOutcome: enumerationOutcome,
      inputDeviceCount: inputDeviceCount, eligibleDeviceCount: eligibleDeviceCount,
      inputResolutionSource: inputResolutionSource, selectedTransport: selectedTransport,
      skippedDefaultTransport: skippedDefaultTransport,
      bindOutcome: bindOutcome, prepareOutcome: prepareOutcome,
      prepareFailedStep: prepareFailedStep, prepareFailedOSStatus: prepareFailedOSStatus,
      prepareFailedOSStatusFourCC: prepareFailedOSStatusFourCC)
    #if DEBUG
      var hookStrings: [String: String] = [:]
      var hookInts: [String: Int] = [:]
      var hookBools: [String: Bool] = [:]
      for (key, value) in props {
        // `Bool` first: a boolean must never be read back as the Int 0 or 1.
        if let flag = value as? Bool {
          hookBools[key] = flag
        } else if let number = value as? Int {
          hookInts[key] = number
        } else if let text = value as? String {
          hookStrings[key] = text
        }
      }
      testEventHook?(
        CapturedTelemetryEvent(
          name: "audio.input_resolution",
          stringProps: hookStrings,
          intProps: hookInts,
          boolProps: hookBools
        ))
    #endif
    postHogLane.capture("audio.input_resolution", properties: props)
  }

  /// The complete `audio.input_resolution` property list (#1714, #1851).
  /// Optional values are omitted when nil because nil means NOT KNOWN; an
  /// explicit zero or false is a real answer and rides as such. #4601: a start
  /// that ended before its resolution or bind was known leaves `default_present`,
  /// `enumeration_outcome` and `bind_outcome` out instead of inventing them.
  static func inputResolutionProperties(
    defaultPresent: Bool?,
    enumerationOutcome: String?,
    inputDeviceCount: Int?,
    eligibleDeviceCount: Int?,
    inputResolutionSource: String?,
    selectedTransport: String?,
    skippedDefaultTransport: String? = nil,
    bindOutcome: String?,
    prepareOutcome: String,
    prepareFailedStep: String?,
    prepareFailedOSStatus: Int?,
    prepareFailedOSStatusFourCC: String?
  ) -> [String: Any] {
    var props: [String: Any] = ["prepare_outcome": prepareOutcome]
    if let present = defaultPresent { props["default_present"] = present }
    if let outcome = enumerationOutcome { props["enumeration_outcome"] = outcome }
    if let bind = bindOutcome { props["bind_outcome"] = bind }
    if let c = inputDeviceCount { props["input_device_count"] = c }
    if let c = eligibleDeviceCount { props["eligible_device_count"] = c }
    if let s = inputResolutionSource { props["input_resolution_source"] = s }
    if let t = selectedTransport { props["selected_transport"] = t }
    // #4601 §3.8: only when Auto deliberately bypassed the default; a bounded transport label.
    if let t = skippedDefaultTransport { props["skipped_default_transport"] = t }
    props.merge(
      inputResolutionFailureProperties(
        step: prepareFailedStep, osStatus: prepareFailedOSStatus,
        fourCC: prepareFailedOSStatusFourCC)
    ) { _, new in new }
    return props
  }

  /// #1851: the failure properties of a cold microphone attempt that did not
  /// finish, for `audio.input_resolution`. Every key is omitted when its value
  /// is not known: nil means NOT KNOWN, never zero and never a default.
  /// `prepare_failed_step` is a producer-controlled label (a fixed HAL or
  /// resolver step name), not a promise of the `String` type; an empty or
  /// `"unknown"` step is left out rather than sent. The status is the signed
  /// `OSStatus` as an `Int` (a negative value stays negative); the four-character
  /// form rides separately and only when all four bytes print.
  static func inputResolutionFailureProperties(
    step: String?, osStatus: Int?, fourCC: String?
  ) -> [String: Any] {
    var props: [String: Any] = [:]
    if let step, !step.isEmpty, step != "unknown" { props["prepare_failed_step"] = step }
    if let osStatus { props["prepare_failed_os_status"] = osStatus }
    if let fourCC, !fourCC.isEmpty { props["prepare_failed_os_status_fourcc"] = fourCC }
    return props
  }

  // MARK: - Errors

  public func pipelineFailed(
    stage: String, errorCategory: String, errorCode: String,
    recoverable: Bool, backend: String?,
    inputResolutionSource: String? = nil
  ) {
    #if DEBUG
      var hookStrings: [String: String] = [
        "stage": stage,
        "error_category": errorCategory,
        "error_code": errorCode,
      ]
      if let b = backend { hookStrings["backend"] = b }
      if let s = inputResolutionSource { hookStrings["input_resolution_source"] = s }
      testEventHook?(
        CapturedTelemetryEvent(
          name: "pipeline.failed",
          stringProps: hookStrings,
          boolProps: ["recoverable": recoverable]
        ))
    #endif
    var props: [String: Any] = [
      "stage": stage,
      "error_category": errorCategory,
      "error_code": errorCode,
      "recoverable": recoverable,
    ]
    if let b = backend { props["backend"] = b }
    // #1714: WHY the microphone was chosen. Distinct from
    // `route_resolution_source`, which is how a TRANSPORT LABEL was derived.
    if let s = inputResolutionSource { props["input_resolution_source"] = s }
    postHogLane.capture("pipeline.failed", properties: props)
  }

  // MARK: - Settings Snapshot

  /// Telemetry Bible Phase 4 (#1173): `config` carries the comprehensive
  /// per-setting projection block (all OTHER user-facing settings, privacy-
  /// projected as low-cardinality strings — see `SettingsProjection`). The
  /// pre-existing fields stay byte-identical (Phase 0/3 contract); `config` adds
  /// the rest as flat `properties` keys so the holistic per-user config can be
  /// reconstructed query-side from this baseline overlaid with `settings.changed`
  /// deltas. Boolean settings appear as `on`/`off` strings in `config` and the
  /// deltas (normalize against the legacy bool `filler_removal` in the query).
  public func settingsSnapshot(
    asrBackend: String, llmProvider: String, recordingMode: String,
    fillerRemoval: Bool, customWordsCount: Int,
    hasApiKeys: Bool,
    microphoneStatus: String, accessibilityStatus: String,
    accessibilityWarningDismissed: Bool,
    snippetsCount: Int, snippetsKeywordIsDefault: Bool,
    config: [String: String] = [:]
  ) {
    var props: [String: Any] = [
      "asr_backend": asrBackend,
      "llm_provider": llmProvider,
      "recording_mode": recordingMode,
      "filler_removal": fillerRemoval,
      "custom_words_count": customWordsCount,
      "has_api_keys": hasApiKeys,
      "microphone_status": microphoneStatus,
      "accessibility_status": accessibilityStatus,
      "accessibility_warning_dismissed": accessibilityWarningDismissed,
      // #2997: retained snippet STATE per launch (how many installs keep snippets, how
      // large). Import attribution is `snippets.imported`; this row cannot carry it.
      "snippets_count": snippetsCount,
      "snippets_keyword_is_default": snippetsKeywordIsDefault,
    ]
    props.merge(config) { _, new in new }
    #if DEBUG
      // #1987: DERIVED from `props`, never re-listed. The previous shape built the
      // test projection independently of the shipped payload, so a test could
      // assert a property the real event did not carry, and every new `config` key
      // had to be remembered twice. Split by value type to keep the existing
      // string/int/bool capture shape.
      testEventHook?(
        CapturedTelemetryEvent(
          name: "settings.snapshot",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: props.compactMapValues { $0 as? Int },
          boolProps: props.compactMapValues { $0 as? Bool }))
    #endif
    postHogLane.capture("settings.snapshot", properties: props)
  }

  /// #2997: one row per Snippet Import ATTEMPT, at its terminal. Shape only: `source`,
  /// `outcome` and `failure` are closed vocabularies owned by `SnippetImportReporter`, the
  /// rest are counts. No trigger, expansion, file name, path or error description ever.
  /// `failure` is present only on a `failed` outcome.
  public func snippetsImported(
    source: String, outcome: String, candidates: Int, added: Int, skippedExisting: Int,
    skippedDuplicateBatch: Int, skippedUnticked: Int, excluded: Int, failure: String?
  ) {
    var props: [String: Any] = [
      "source": source,
      "outcome": outcome,
      "candidates": candidates,
      "added": added,
      "skipped_existing": skippedExisting,
      "skipped_duplicate_batch": skippedDuplicateBatch,
      "skipped_unticked": skippedUnticked,
      "excluded": excluded,
    ]
    if let failure { props["failure"] = failure }
    #if DEBUG
      // Derived from the same dictionary PostHog receives (#1987), and the whole dictionary.
      testRawPropertiesHook?("snippets.imported", props)
      testEventHook?(
        CapturedTelemetryEvent(
          name: "snippets.imported",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: props.compactMapValues { $0 as? Int },
          doubleProps: props.compactMapValues { $0 as? Double },
          boolProps: props.compactMapValues { $0 as? Bool }))
    #endif
    postHogLane.capture("snippets.imported", properties: props)
  }

  /// Telemetry Bible Phase 4 (#1173): a single user-facing setting changed
  /// post-launch, coalesced into one truthful delta per logical setting (no-op
  /// bursts skipped). `source` distinguishes a direct user change (`user`) from
  /// a system auto-correction such as model canonicalization (`system`); both
  /// are emitted so query-side reconstruction never goes stale. `from`/`to` are
  /// privacy-projected (no raw model strings, key codes, or locked language
  /// codes). Onboarding-time writes are suppressed (the onboarding-completion
  /// baseline captures the final state).
  public func settingsChanged(setting: String, from: String, to: String, source: String) {
    let props: [String: Any] = [
      "setting": setting,
      "from": from,
      "to": to,
      "source": source,
    ]
    #if DEBUG
      // #1987: derived from the same dictionary PostHog receives.
      testEventHook?(
        CapturedTelemetryEvent(
          name: "settings.changed", stringProps: props.compactMapValues { $0 as? String }))
    #endif
    postHogLane.capture("settings.changed", properties: props)
  }

  /// Telemetry Bible Phase 4 (#1173): an API key was saved or removed. `action`
  /// is `save` (code can't cheaply tell first-add from overwrite) or `remove`;
  /// `result` is `success` or `failure`. Key material is never logged.
  public func apiKeyChanged(provider: String, action: String, result: String) {
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "api_key.changed",
          stringProps: [
            "provider": provider,
            "action": action,
            "result": result,
          ]))
    #endif
    postHogLane.capture(
      "api_key.changed",
      properties: [
        "provider": provider,
        "action": action,
        "result": result,
      ])
  }

  /// Telemetry Bible Phase 4 (#1173): an API-key validation actually ran and
  /// reached a terminal result (`valid` / `invalid` / `provider_unavailable` /
  /// `error`). NOT emitted for the missing-key guard (no validation ran).
  /// `source` is `save` (user pressed Save) or `model_discovery` (a refresh /
  /// provider-switch discovery pass). `modelCount`/`discoveryOutcome`
  /// (`"models_found"` / `"zero_models"`, issue #158) are optional so a
  /// successful discovery that finds zero models is distinguishable from a
  /// healthy one with real models — previously both read `result: "valid"`
  /// with no way to tell them apart. Optional and defaulted so existing
  /// callers (and their tests) stay source-compatible.
  public func apiKeyValidationCompleted(
    provider: String, result: String, source: String,
    modelCount: Int? = nil, discoveryOutcome: String? = nil
  ) {
    #if DEBUG
      var stringProps: [String: String] = [
        "provider": provider,
        "result": result,
        "source": source,
      ]
      if let discoveryOutcome { stringProps["discovery_outcome"] = discoveryOutcome }
      var intProps: [String: Int] = [:]
      if let modelCount { intProps["model_count"] = modelCount }
      testEventHook?(
        CapturedTelemetryEvent(
          name: "api_key.validation_completed",
          stringProps: stringProps,
          intProps: intProps))
    #endif
    var properties: [String: Any] = [
      "provider": provider,
      "result": result,
      "source": source,
    ]
    if let modelCount { properties["model_count"] = modelCount }
    if let discoveryOutcome { properties["discovery_outcome"] = discoveryOutcome }
    postHogLane.capture(
      "api_key.validation_completed",
      properties: properties)
  }

  /// Telemetry Bible Phase 2 (#1171): a settings change could not be applied
  /// immediately (a recording was in flight, or crash-recovery was replaying),
  /// so it was deferred to the next idle/recording-start. Bypass, not a failure.
  public func settingsChangeBlocked(
    setting: String, requested: String, activeBackend: String,
    reason: String, parakeetState: String, whisperState: String,
    /// #5414: present only when a Cohere model is wanted or active.
    cohereState: String? = nil
  ) {
    var props = [
      "setting": setting,
      "requested": requested,
      "active_backend": activeBackend,
      "reason": reason,
      "parakeet_state": parakeetState,
      "whisper_state": whisperState,
    ]
    if let cohereState { props["cohere_state"] = cohereState }
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "settings.change_blocked",
          stringProps: props))
    #endif
    postHogLane.capture(
      "settings.change_blocked",
      properties: props)
  }

  /// Telemetry Bible Phase 2 (#1171): a settings change actually took effect.
  /// `deferred` = false when applied immediately while idle, true when applied
  /// via the next-idle/recording-start/recovery-completion reconciliation.
  /// Emitted only after the swap verifies (active == requested). `deferMs` is the
  /// time the change waited while deferred (0 when applied immediately); `switchMs`
  /// is the mechanical switch duration. Both metadata only.
  public func settingsChangeApplied(
    setting: String, from: String, to: String, deferred: Bool,
    deferMs: Int = 0, switchMs: Int = 0
  ) {
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "settings.change_applied",
          stringProps: ["setting": setting, "from": from, "to": to],
          intProps: ["defer_ms": deferMs, "switch_ms": switchMs],
          boolProps: ["deferred": deferred]))
    #endif
    postHogLane.capture(
      "settings.change_applied",
      properties: [
        "setting": setting,
        "from": from,
        "to": to,
        "deferred": deferred,
        "defer_ms": deferMs,
        "switch_ms": switchMs,
      ])
  }

  /// Telemetry Bible Phase 2 (#1171): a backend switch was superseded mid-flight
  /// by a newer selection (the user flipped again during the `await`). Surfaces
  /// engine-toggle churn. Metadata only (engine identities).
  public func engineSwitchSuperseded(from: String, to: String) {
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "engine.switch_superseded",
          stringProps: ["from": from, "to": to]))
    #endif
    postHogLane.capture(
      "engine.switch_superseded",
      properties: ["from": from, "to": to])
  }

  /// Telemetry Bible Phase 2 (#1171): the warm/load of a just-switched engine
  /// failed. The switch itself is nonthrowing, so this is the only place a load
  /// failure for a switch surfaces. Metadata only (engine identity + reason).
  ///
  /// #5414: `switchedBack` is true when the previous model was reloaded and stays selected; nil
  /// omits the key (every older call site).
  public func engineSwitchFailed(engine: String, reason: String, switchedBack: Bool? = nil) {
    var props: [String: Any] = ["engine": engine, "reason": reason]
    if let switchedBack { props["switched_back"] = switchedBack }
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "engine.switch_failed",
          stringProps: ["engine": engine, "reason": reason],
          boolProps: switchedBack.map { ["switched_back": $0] } ?? [:]))
    #endif
    postHogLane.capture("engine.switch_failed", properties: props)
  }

  /// Telemetry Bible Phase 2 (#1171): a coordinator-owned background warm of an
  /// engine completed. `outcome` is "ready" or "failed"; `durationMs` is the warm
  /// duration. Per-engine so warm cost can be tracked by backend. Metadata only.
  public func engineWarm(engine: String, durationMs: Int, outcome: String) {
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "engine.warm",
          stringProps: ["engine": engine, "outcome": outcome],
          intProps: ["duration_ms": durationMs]))
    #endif
    postHogLane.capture(
      "engine.warm",
      properties: ["engine": engine, "duration_ms": durationMs, "outcome": outcome])
  }

  // MARK: - AI Diagnostics

  /// One summary event per diagnostics check run.
  /// Trigger: "app_launch", "delayed_recheck", "manual_refresh", "provider_switch",
  /// "settings_open", "import_door", and the automatic repairs "app_active", "polished_take",
  /// "download_wait" (#3897, at most two per recovery epoch together).
  public func aiDiagnosticsRunCompleted(
    report: AppleIntelligenceAvailabilityReport, trigger: String
  ) {
    var props: [String: Any] = [
      "overall_status": report.overallStatus.rawValue,
      "failure_reasons": report.failureReasons.map(\.rawValue).joined(separator: ","),
      "check_duration_ms": report.checkDurationMs,
      "os_version": report.osVersion,
      "hardware_class": report.hardwareClass,
      "trigger": trigger,
    ]
    for (name, result) in report.gates.allGates {
      let key = name.lowercased().replacingOccurrences(of: " ", with: "_")
      props["gate_\(key)_status"] = result.status.rawValue
      if let ms = result.durationMs { props["gate_\(key)_ms"] = ms }
    }
    postHogLane.capture("ai_diagnostics.run_completed", properties: props)
  }

  // MARK: - Multilingual v1 (language detection lifecycle)
  //
  // Events per docs/feature-requests/multilingual-v1.md § Telemetry.
  // All methods are fire-and-forget and PII-free (lang codes + numeric stats only).
  // The `environment` property (production/development) is globally registered on
  // PostHog init (see ObservabilityBootstrap) so every capture below inherits it.

  /// Emitted after `LanguageDetector.detect` completes for any outcome (accepted or abstained).
  public func trackLanguageDetected(
    lang: String?,
    confidence: Double,
    margin: Double,
    voicedDuration: TimeInterval,
    abstained: Bool,
    sessionPreferredLang: String?,
    usedSticky: Bool,
    lidWindowCount: Int
  ) {
    var props: [String: Any] = [
      "lang": lang ?? "nil",
      // #2980: the three numbers travel as Double (see `onboardingStepCompleted`).
      "confidence": confidence,
      "margin": margin,
      "duration_bucket": Self.durationBucket(voicedDuration),
      "voiced_duration_s": voicedDuration,
      "abstained": abstained,
      "used_sticky": usedSticky,
      "lid_window_count": lidWindowCount,
    ]
    if let pref = sessionPreferredLang {
      props["session_preferred_lang"] = pref
    }
    postHogLane.capture("language.detected", properties: props)
  }

  /// Emitted when the user confirms a choice in the Dictation language sheet.
  ///
  /// Both directions, not only locks: `toLang` carries `"auto"` when the user
  /// returns to auto-detect, matching the value `fromLang` already used when
  /// leaving it. A reading that counts only locks will undercount the sheet's
  /// use and read a return to Auto as no event at all.
  /// `fromLang` is the prior mode ("auto" if unlocked, else prior ISO code).
  /// `reason` is one of: "first_time", "after_bad_detect", "preference".
  public func trackManualLockUsed(fromLang: String, toLang: String, reason: String) {
    postHogLane.capture(
      "language.manual_lock_used",
      properties: [
        "from_lang": fromLang,
        "to_lang": toLang,
        "reason": reason,
      ])
  }

  /// Emitted when two different languages are accepted in the same session within 5 minutes.
  /// Fired from the detector's flip-flop path (piggybacks on the passive-chip trigger).
  public func trackLanguageFlip(fromLang: String, toLang: String, confidenceBoth: Double) {
    postHogLane.capture(
      "language.flip",
      properties: [
        "from_lang": fromLang,
        "to_lang": toLang,
        "confidence_both": confidenceBoth,  // #2980: Double
      ])
  }

  // #2066: `trackCorrectionAfterInsert` (`language.correction_after_insert`) was
  // deleted here. It shipped in W6/#248 with its own TODO saying it had no call
  // site, so that "the analytics schema is ready" — and then had none for the
  // whole life of the event. A declared-but-uncalled emitter is worse than no
  // emitter: querying the event returns empty, and an empty result cannot
  // distinguish "users never correct pasted text" from "we never wired it",
  // which are opposite investigations.
  //
  // Deleted rather than wired because wiring it is not a wiring job. It needs
  // the paste cascade to observe post-insert user EDITS, via an AX observer on
  // the focused text field or a clipboard-diff heuristic — new product
  // behaviour, which `observability-operations.md`
  // RULE: instrumentation-stays-observation-only forbids adding to expose a
  // metric. If that observation is ever wanted, it needs its own ticket and the
  // emitter can be restored as part of that work.

  /// Emitted when LID abstains (returned nil language).
  /// `reason` is one of: "too_short", "low_confidence", "narrow_margin".
  public func trackLIDAbstained(
    voicedDuration: TimeInterval,
    top1Prob: Double,
    top1Lang: String?,
    reason: String
  ) {
    var props: [String: Any] = [
      "voiced_duration": voicedDuration,  // #2980: Double
      "top1_prob": top1Prob,
      "reason": reason,
    ]
    if let l = top1Lang { props["top1_lang"] = l }
    postHogLane.capture("language.lid_abstained", properties: props)
  }

  /// Emitted per transcription: surfaces real-time factor per language+model for
  /// per-language perf dashboards. Kept separate from `dictation.completed` (generic) so
  /// the multilingual dashboard can slice by lang without schema churn elsewhere.
  ///
  /// #2060: `$value` holds `msPerAudioSecond`, a RATE, not a duration — decided
  /// and kept. This event exists so the multilingual dashboard can compare
  /// transcription speed ACROSS languages, and a raw duration cannot do that
  /// (a long German clip would outrank a short English one on nothing but
  /// length). The rate is normalised and therefore the quantity worth
  /// aggregating, so it owns the slot. The duration is still carried, beside it,
  /// as `duration_s`. A rate is not in the seconds-vs-milliseconds family the
  /// #2060 sweep was about; it is a different quantity, named as one.
  public func trackTranscriptionLatency(
    lang: String?,
    model: String,
    durationSeconds: Double,
    msPerAudioSecond: Double
  ) {
    var props: [String: Any] = [
      "model": model,
      "duration_s": durationSeconds,  // #2980: Double
      "ms_per_audio_s": msPerAudioSecond,
      "$value": msPerAudioSecond,
    ]
    if let l = lang { props["lang"] = l }
    postHogLane.capture("language.transcription_latency", properties: props)
  }

  // MARK: - Multilingual helpers

  /// Spec-defined voiced-duration buckets. Single source of truth so the
  /// detector call site and UI debug views agree on labels.
  private static func durationBucket(_ seconds: TimeInterval) -> String {
    switch seconds {
    case ..<1.0: return "<1s"
    case ..<2.5: return "1-2.5s"
    case ..<5.0: return "2.5-5s"
    case ..<10.0: return "5-10s"
    case ..<15.0: return "10-15s"
    default: return "15s+"
    }
  }

  // MARK: - File import run outcome (#3069)

  /// Terminal outcome for one Transcribe a File run: which engine, whether it succeeded, and
  /// (on success) whether the polisher it was configured with succeeded. Shape only, matching
  /// every other `file_import_*` event's privacy floor: never a file name, never a word of the
  /// transcript, never a raw error string.
  public enum FileImportRunOutcome: String, Sendable, Equatable {
    case success
    case asrFailed = "asr_failed"
    case noSpeech = "no_speech"
    case historySaveFailed = "history_save_failed"
  }

  /// Whether THIS invocation attempted ASR. `nil` on a re-polish ("Clean it again"), which
  /// reaches the same terminal (`finishRun`) without running the engine again.
  public enum FileImportASROutcome: String, Sendable, Equatable {
    case success
    case failed
    case noSpeech = "no_speech"
  }

  /// `failed` means the polisher was asked and produced nothing for every part — distinct
  /// from `skipped`, which means no part ever asked (no provider chosen, or every part was a
  /// deliberate bypass such as too-short input). Conflating the two would count "the user
  /// picked no polisher" as an engine failure.
  public enum FileImportPolishOutcome: String, Sendable, Equatable {
    case success
    case partial
    case failed
    case skipped
    case notReady = "not_ready"
  }

  public func trackFileImportCompleted(
    outcome: FileImportRunOutcome,
    asrBackend: ASRBackendType,
    // #3546 §3.7 T1: frozen with the run's configuration; nil omits the keys.
    model: ASRModelAttribution?,
    durationSeconds: TimeInterval,
    asrOutcome: FileImportASROutcome? = nil,
    polishOutcome: FileImportPolishOutcome? = nil,
    polishProvider: LLMProvider? = nil,
    polishModel: String? = nil,
    /// #4473: the EG-1 size the run froze (`full`/`mini`/`micro`); omitted for other polishers.
    polishModelSize: String? = nil
  ) {
    var props: [String: Any] = [
      "outcome": outcome.rawValue,
      "asr_backend": asrBackend.rawValue,
      "duration_bucket": Self.fileImportDurationBucket(durationSeconds),
    ]
    if let asrOutcome {
      props["asr_outcome"] = asrOutcome.rawValue
    }
    if let polishOutcome {
      props["polish_outcome"] = polishOutcome.rawValue
    }
    if let polishProvider, polishProvider != .none {
      props["polish_provider"] = polishProvider.rawValue
      if let polishModel, !polishModel.isEmpty {
        props["polish_model"] = polishModel
      }
      if polishProvider == .egOne, let polishModelSize {
        props["polish_model_size"] = polishModelSize
      }
    }
    props.addModelAttribution(model)

    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "file_import_completed",
          stringProps: props.compactMapValues { $0 as? String }
        ).withModelProperties(props))
    #endif

    postHogLane.capture("file_import_completed", properties: props)
  }

  // MARK: - EnviousMeet (#3972 R11)

  /// One row per meeting attempt, at its terminal (`MeetingEndedTelemetry`). Shape only: no
  /// title, speaker name, word, path, file name, app name or id.
  public func trackMeetingEnded(_ event: MeetingEndedTelemetry) {
    let props = Self.meetingEndedProperties(event)
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "meeting.ended",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: props.compactMapValues { $0 is Bool ? nil : $0 as? Int },
          doubleProps: props.compactMapValues { $0 as? Double },
          boolProps: props.compactMapValues { $0 as? Bool }))
    #endif
    postHogLane.capture("meeting.ended", properties: props)
    // #4355 PR B: the same echo-cleanup facts as a content-free Sentry breadcrumb, so an error
    // later in the session shows how the last meeting's echo cleanup went. Counts and closed
    // values only (`meetingEchoBreadcrumbData`); nothing when the attempt has no echo summary.
    if let data = Self.meetingEchoBreadcrumbData(event) {
      SentryBreadcrumb.add(stage: "meeting", message: "meeting ended (echo cleanup)", data: data)
    }
    // #4355 PR C: the live speaker facts on the same content-free route.
    if let data = Self.meetingLiveSpeakersBreadcrumbData(event) {
      SentryBreadcrumb.add(stage: "meeting", message: "meeting ended (live speakers)", data: data)
    }
  }

  /// #4355 PR C: the `live_*` keys of the `meeting.ended` payload, for the Sentry breadcrumb;
  /// nil without a live speaker summary.
  static func meetingLiveSpeakersBreadcrumbData(_ event: MeetingEndedTelemetry) -> [String: Any]? {
    guard event.liveSpeakers != nil else { return nil }
    return meetingEndedProperties(event).filter { $0.key.hasPrefix("live_") }
  }

  /// #4355 PR C: one row per completed Speaker labels load check (Settings, after a download or
  /// when the card first shows an admitted model). `outcome` is `loaded` or `failed`; a check
  /// stopped by a meeting or Remove is not a result and sends nothing. Shape only: the bundled
  /// model revision and the macOS version at the check, never a path, name or error text. The
  /// Mac model comes from `app.launched` by install (it never changes for one).
  public func trackSpeakerLabelsLoadCheck(loaded: Bool, modelRevision: String?) {
    // The macOS version at THIS check (it can change between launches), in `app.launched`'s
    // format; the Mac model stays on `app.launched` (fixed per install).
    let os = ProcessInfo.processInfo.operatingSystemVersion
    var props: [String: Any] = [
      "outcome": loaded ? "loaded" : "failed",
      "os_version": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
    ]
    if let modelRevision { props["model_revision"] = modelRevision }
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "speaker_labels.load_check",
          stringProps: props.compactMapValues { $0 as? String }, intProps: [:], doubleProps: [:],
          boolProps: [:]))
    #endif
    postHogLane.capture("speaker_labels.load_check", properties: props)
  }

  /// #4355 PR B: the `aec_*` keys of the `meeting.ended` payload, for the Sentry breadcrumb; nil
  /// without an echo summary.
  static func meetingEchoBreadcrumbData(_ event: MeetingEndedTelemetry) -> [String: Any]? {
    guard event.echo != nil else { return nil }
    return meetingEndedProperties(event).filter { $0.key.hasPrefix("aec_") }
  }

  /// The `meeting.ended` payload. Numbers stay numbers (`processing_seconds` and `rtf` are
  /// `Double` seconds and a ratio, the counts `Int`), `disk_stopped` a `Bool`; `entry_point`
  /// and `disk_stopped` are omitted when not known (an attempt recovered after a relaunch), and
  /// `engine` (a `MeetingEngineChoice` raw value, the model the attempt resolved to) when the attempt
  /// never resolved one (#3973 C3).
  /// #4121: `call_output_transport` (string), `call_capture_rate_hz`, `call_rebuilds` and
  /// `call_reports_omitted` (`Int`) are omitted when the attempt has no call-sound summary.
  /// #4013: `speaker_names_surface` and `speaker_names_outcome` (strings) and `auto_named_count`
  /// (`Int`) are each omitted when not known. `speaker_reads_unusable_share_bucket`,
  /// `speaker_reads_unusable_reason` and `speaker_reads_tolerated_bucket` (strings) are omitted
  /// without a committed naming summary or capture attempts; the tolerated bucket also when a
  /// segment predates its counter.
  /// #4436: `speaker_reads_skipped_page_share_bucket` (string): naming walks with a web page
  /// refused for its address over recorded walks; omitted when that count is unknown, nothing
  /// walked, or there is no read health.
  /// #4248: `mute_follow_enabled` (`Bool`), `mute_eligible_seconds_bucket`, `mute_reads_bucket`
  /// and, when anything was eligible, `mute_silenced_share_bucket` and `mute_unknown_share_bucket`
  /// (strings); all omitted when the attempt has no mute summary.
  /// #4355 PR B: `aec_eligible_ms` and `aec_passthrough_ms` (`Int` whole milliseconds of
  /// microphone audio offered to echo cleanup, and the part written with raw audio as its cleaned
  /// copy; passthrough ≤ eligible), `aec_reset_count` (`Int`, resets that ran) and
  /// `aec_reset_reason` (`none`, one `MeetingEchoSummary.ResetCause`, or `multiple`), all omitted
  /// when the attempt has no echo summary; `aec_init_outcome` (`ok`, `failed`, `no_reference`)
  /// also omitted when the library was never asked to start.
  static func meetingEndedProperties(_ event: MeetingEndedTelemetry) -> [String: Any] {
    var props: [String: Any] = [
      "outcome": event.outcome.rawValue,
      "duration_bucket": fileImportDurationBucket(event.durationSeconds),
      "mic_track": event.microphoneTrack.rawValue,
      "system_track": event.callSoundTrack.rawValue,
      "speaker_count_bucket": meetingSpeakerCountBucket(event.speakerCount),
      "processing_seconds": event.processingSeconds.isFinite ? event.processingSeconds : 0,
      "rtf": event.realTimeFactor,
      "yield_count": event.yieldCount,
      "gap_count": event.gapCount,
      "echo_hidden_count_bucket": meetingEchoHiddenBucket(event.echoHiddenCount),
      "summary_plan": event.summaryPlan.rawValue,
      "has_notes": event.hasNotes,
    ]
    if let entryPoint = event.entryPoint { props["entry_point"] = entryPoint.rawValue }
    // #3973 C3: omitted when the attempt never resolved an engine.
    if let engine = event.engine { props["engine"] = engine.rawValue }
    // #5414: omitted when no pass finished; a known 0 is sent as 0.
    if let stopped = event.stoppedEarlyPieces { props["stopped_early_pieces"] = stopped }
    if let diskStopped = event.diskStopped { props["disk_stopped"] = diskStopped }
    if let transport = event.callOutputTransport { props["call_output_transport"] = transport }
    if let rate = event.callCaptureRateHz { props["call_capture_rate_hz"] = rate }
    if let rebuilds = event.callRebuilds { props["call_rebuilds"] = rebuilds }
    if let omitted = event.callReportsOmitted { props["call_reports_omitted"] = omitted }
    if let surface = event.speakerNamesSurface { props["speaker_names_surface"] = surface.rawValue }
    if let outcome = event.speakerNamesOutcome { props["speaker_names_outcome"] = outcome.rawValue }
    if let count = event.autoNamedCount { props["auto_named_count"] = count }
    if let reads = event.speakerReadHealth {
      props["speaker_reads_unusable_share_bucket"] = meetingShareBucket(reads.unusableShare)
      props["speaker_reads_unusable_reason"] = reads.unusableReason.rawValue
      if let failure = reads.firstZoomReadFailure?.token {
        props["speaker_reads_first_zoom_failure"] = failure
      }
      if let tolerated = reads.toleratedFailures {
        props["speaker_reads_tolerated_bucket"] = speakerToleratedBucket(tolerated)
      }
      // #4436: filter activity, not failed meetings; omitted when unknown or nothing walked.
      if let share = reads.skippedPageShare {
        props["speaker_reads_skipped_page_share_bucket"] = meetingShareBucket(share)
      }
    }
    if let mute = event.muteFollow {
      props["mute_follow_enabled"] = mute.enabledAtStop
      props["mute_eligible_seconds_bucket"] =
        mute.eligibleSeconds > 0 ? fileImportDurationBucket(mute.eligibleSeconds) : "0"
      props["mute_reads_bucket"] = meetingMuteReadsBucket(mute.reads)
      if let share = mute.silencedShare { props["mute_silenced_share_bucket"] = meetingShareBucket(share) }
      if let share = mute.unknownShare { props["mute_unknown_share_bucket"] = meetingShareBucket(share) }
    }
    // #4355 PR B: echo cleanup, counts and closed values only; omitted when not known.
    if let echo = event.echo {
      props["aec_eligible_ms"] = echo.eligibleMs
      props["aec_passthrough_ms"] = echo.passthroughMs
      props["aec_reset_count"] = echo.resetCount
      props["aec_reset_reason"] = echo.resetReason
      if let outcome = echo.initOutcome { props["aec_init_outcome"] = outcome.rawValue }
    }
    // #4355 PR C: live speaker labels, counts and closed values only; omitted when not known.
    if let live = event.liveSpeakers {
      props["live_speaker_state"] = live.state.rawValue
      if let revision = live.modelRevision { props["live_speaker_model_revision"] = revision }
      if let share = live.attributedShare { props["live_attributed_share"] = meetingShareBucket(share) }
      props["live_named_speaker_count"] = live.namedSpeakers
      props["live_backlog_skipped_ms"] = live.backlogSkippedMs
      props["live_update_drops"] = live.updateDrops
      props["live_unpositioned_ms"] = live.unpositionedMs
      props["live_words_unpositioned_ms"] = live.liveWordsUnpositionedMs
    }
    // #5466: whether a calling site's panel named the other party; a yes or no, never who.
    if let read = event.callerRead { props["caller_read"] = read }
    // #4249: stop provenance; each key only when known (a recovered attempt has none).
    if let provenance = event.provenance {
      if let reason = provenance.stopReason { props["stop_reason"] = reason.rawValue }
      if let link = provenance.callLink { props["call_link"] = link.rawValue }
      if let trigger = provenance.endTrigger { props["end_trigger"] = trigger.rawValue }
      if let keeps = provenance.keepCount { props["keep_count_bucket"] = meetingKeepCountBucket(keeps) }
    }
    return props
  }

  /// #4249: Keep recording presses in one recording: `0`, `1`, `2`, `3+`.
  static func meetingKeepCountBucket(_ count: Int) -> String {
    switch count {
    case ...0: return "0"
    case 1: return "1"
    case 2: return "2"
    default: return "3+"
    }
  }

  /// #4013 reading resilience §3.4: failed reads tolerated in one recording: `0`, `1-99`,
  /// `100-999`, `1000+`.
  static func speakerToleratedBucket(_ count: Int) -> String {
    switch count {
    case ...0: return "0"
    case 1...99: return "1-99"
    case 100...999: return "100-999"
    default: return "1000+"
    }
  }

  /// #4248: a share of eligible time: `0`, `<5%`, `5-25%`, `25-50%`, `50-75%`, `75%+`.
  static func meetingShareBucket(_ share: Double) -> String {
    switch share {
    case ...0: return "0"
    case ..<0.05: return "<5%"
    case ..<0.25: return "5-25%"
    case ..<0.5: return "25-50%"
    case ..<0.75: return "50-75%"
    default: return "75%+"
    }
  }

  /// #4248: mute readings decided (about two a second while a call is bound): `0`, `1-99`,
  /// `100-999`, `1000-4999`, `5000+`.
  static func meetingMuteReadsBucket(_ count: Int) -> String {
    switch count {
    case ...0: return "0"
    case 1...99: return "1-99"
    case 100...999: return "100-999"
    case 1000...4999: return "1000-4999"
    default: return "5000+"
    }
  }

  /// #3972 R48, R54; #4443: one `meeting.summary_finished` row per summary attempt, at its end.
  /// Closed enums (`outcome`, `provider_kind`, `provider`, optional `fallback`, and optional
  /// `failure_reason` when `outcome == .failed` or `fallback != nil`): never text, model names
  /// or ids.
  public func trackMeetingSummaryFinished(_ event: MeetingSummaryFinishedTelemetry) {
    let props = Self.meetingSummaryFinishedProperties(event)
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "meeting.summary_finished",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: [:], doubleProps: [:], boolProps: [:]))
    #endif
    recordMeetingSummaryInDiagnosticsDiary(props)
    postHogLane.capture("meeting.summary_finished", properties: props)
  }

  static func meetingSummaryFinishedProperties(_ event: MeetingSummaryFinishedTelemetry)
    -> [String: Any]
  {
    var props: [String: Any] = [
      "outcome": event.outcome.rawValue,
      "provider_kind": event.providerKind.rawValue,
      "provider": event.provider.rawValue,
    ]
    if let fallback = event.fallback {
      props["fallback"] = fallback.rawValue
    }
    if let reason = event.failureReason {
      props["failure_reason"] = reason.rawValue
    }
    return props
  }

  /// #5652: one `meeting.note_sent` row per finished send, update or remove of a meeting note.
  /// Closed values and flags only: never a name, folder, title, domain, path or id.
  public func trackMeetingNoteSent(_ event: MeetingNoteSentTelemetry) {
    let props = Self.meetingNoteSentProperties(event)
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "meeting.note_sent",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: [:], doubleProps: [:],
          boolProps: props.compactMapValues { $0 as? Bool }))
    #endif
    postHogLane.capture("meeting.note_sent", properties: props)
  }

  /// `reason` is sent only when the outcome is not `done`. The app is `note_app`, because every
  /// row's `app` is overwritten with our own product name.
  static func meetingNoteSentProperties(_ event: MeetingNoteSentTelemetry) -> [String: Any] {
    var props: [String: Any] = [
      "note_app": meetingNoteAppValue(event.app),
      "action": event.action.rawValue,
      "by": event.by.rawValue,
      "outcome": event.outcome.rawValue,
      "part_summary": event.parts.summary,
      "part_own_notes": event.parts.ownNotes,
      "part_transcript": event.parts.transcript,
      "known_client": event.knownClient,
    ]
    if event.outcome != .done, let reason = event.reason {
      props["reason"] = meetingNoteFailureValue(reason)
    }
    return props
  }

  private static func meetingNoteAppValue(_ app: NoteApp) -> String {
    switch app {
    case .obsidian: "obsidian"
    case .notion: "notion"
    case .appleNotes: "apple_notes"
    }
  }

  private static func meetingNoteFailureValue(_ reason: NoteSendFailure) -> String {
    switch reason {
    case .offline: "offline"
    case .serverUnavailable: "server_unavailable"
    case .vaultMissing: "vault_missing"
    case .folderMissing: "folder_missing"
    case .permissionRefused: "permission_refused"
    case .signInNeeded: "sign_in_needed"
    case .signInUnreadable: "sign_in_unreadable"
    case .blockedByAdmin: "blocked_by_admin"
    case .placeReadOnly: "place_read_only"
    case .noteLocked: "note_locked"
    case .otherWorkspace: "other_workspace"
    case .holdsPages: "holds_pages"
    case .holdsFiles: "holds_files"
    case .tooLarge: "too_large"
    case .appChanged: "app_changed"
    case .typingNotSaved: "typing_not_saved"
    case .writeFailed: "write_failed"
    case .recordNotSaved: "record_not_saved"
    case .noteMissing: "note_missing"
    case .unclear: "unclear"
    }
  }

  /// #4017 R8: one `meeting.setup` row per visit to EnviousMeet's setup that finished or left.
  /// Closed enums and a duration only; never calendar or event content.
  public func trackMeetingSetup(_ event: MeetingSetupTelemetry) {
    let props = Self.meetingSetupProperties(event)
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "meeting.setup",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: [:], doubleProps: props.compactMapValues { $0 as? Double },
          boolProps: [:]))
    #endif
    postHogLane.capture("meeting.setup", properties: props)
  }

  /// #4012 c1 C3: one `meeting.call_prompt` row per answered or timed-out call prompt, and per
  /// call started by itself. Closed enums only.
  public func trackMeetingCallPrompt(_ event: MeetingCallPromptTelemetry) {
    let props = Self.meetingCallPromptProperties(event)
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "meeting.call_prompt",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: [:], doubleProps: [:], boolProps: [:]))
    #endif
    postHogLane.capture("meeting.call_prompt", properties: props)
  }

  /// #4121: one `meeting.call_sound_capture` row per call-sound rebuild or stop (at most 24 per
  /// meeting; the call-sound tap counts the rest). Closed vocabularies, rates and a transport class:
  /// never audio, text, device names or UIDs.
  public func trackMeetingCallSoundCapture(
    outcome: String, reason: String?, configuredRateHz: Int?, nominalRateHz: Int?,
    measuredRateBucket: String?, outputTransport: String?
  ) {
    let props = Self.meetingCallSoundCaptureProperties(
      outcome: outcome, reason: reason, configuredRateHz: configuredRateHz,
      nominalRateHz: nominalRateHz, measuredRateBucket: measuredRateBucket,
      outputTransport: outputTransport)
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "meeting.call_sound_capture",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: props.compactMapValues { $0 as? Int }, doubleProps: [:], boolProps: [:]))
    #endif
    postHogLane.capture("meeting.call_sound_capture", properties: props)
  }

  /// The `meeting.call_sound_capture` payload: `outcome` and `reason` (`none` when there is
  /// none) always; `configured_rate_hz` and `nominal_rate_hz` (`Int`), `measured_rate_bucket`
  /// and `output_transport` only when known.
  static func meetingCallSoundCaptureProperties(
    outcome: String, reason: String?, configuredRateHz: Int?, nominalRateHz: Int?,
    measuredRateBucket: String?, outputTransport: String?
  ) -> [String: Any] {
    var props: [String: Any] = ["outcome": outcome, "reason": reason ?? "none"]
    if let configuredRateHz { props["configured_rate_hz"] = configuredRateHz }
    if let nominalRateHz { props["nominal_rate_hz"] = nominalRateHz }
    if let measuredRateBucket { props["measured_rate_bucket"] = measuredRateBucket }
    if let outputTransport { props["output_transport"] = outputTransport }
    return props
  }

  static func meetingCallPromptProperties(_ event: MeetingCallPromptTelemetry) -> [String: Any] {
    ["call_app": event.family.rawValue, "answer": event.answer.rawValue, "mode": event.mode]
  }

  static func meetingSetupProperties(_ event: MeetingSetupTelemetry) -> [String: Any] {
    [
      "outcome": event.outcome.rawValue, "screen": event.screen.rawValue,
      "seconds": event.seconds, "microphone": event.microphone.rawValue,
      "call_sound": event.callSound.rawValue, "calendar": event.calendar.rawValue,
    ]
  }

  /// Speakers across both tracks: `0` (no turns), `1`, `2`, `3-4`, `5+` (the file-import scale
  /// with a `0` for a meeting that produced no speech).
  static func meetingSpeakerCountBucket(_ count: Int) -> String {
    switch count {
    case ...0: return "0"
    case 1: return "1"
    case 2: return "2"
    case 3...4: return "3-4"
    default: return "5+"
    }
  }

  /// Hidden echo turns: `0`, `1-5`, `6-20`, `21+` (the file-import turn-count scale).
  static func meetingEchoHiddenBucket(_ count: Int) -> String {
    switch count {
    case ...0: return "0"
    case 1...5: return "1-5"
    case 6...20: return "6-20"
    default: return "21+"
    }
  }

  /// `attemptedParts` excludes deliberate bypasses (no provider, too-short input); an import
  /// with zero attempted parts was never asking the polisher to do anything, which is
  /// `.skipped`, not `.failed`.
  public static func fileImportPolishOutcome(
    attemptedParts: Int, polishedParts: Int
  ) -> FileImportPolishOutcome {
    guard attemptedParts > 0 else { return .skipped }
    guard polishedParts > 0 else { return .failed }
    return polishedParts >= attemptedParts ? .success : .partial
  }

  // MARK: - File import speaker step (#2809)

  /// Shape-only telemetry for the dormant, phase-2 speaker step: never text, never a file
  /// name. `speaker_bucket` is present only on `single`/`labeled` — there is no valid count
  /// on `failed`/`timed_out`. `word_timing_coverage_bucket` is `none` for BOTH "the
  /// coordinator received no coverage at all" (an engine that gave no timing data) and "the
  /// mapper reported a real, empty coverage" — this bucket does not distinguish the two, on
  /// purpose: a dashboard reading it only needs "were there usable word timings", not why
  /// not (found by second-pass review, which read the two as distinguished; they are not).
  public func trackFileImportSpeakers(
    outcome: SpeakerAnalysis, durationSeconds: TimeInterval, analysisMs: Int,
    wordTimingCoverage: ASRWordTimingCoverage?
  ) {
    var props: [String: Any] = [
      "outcome": Self.fileImportSpeakerOutcome(outcome),
      "duration_bucket": Self.fileImportDurationBucket(durationSeconds),
      "analysis_ms": analysisMs,
      "word_timing_coverage_bucket": Self.wordTimingCoverageBucket(wordTimingCoverage),
    ]
    if let speakerBucket = Self.fileImportSpeakerBucket(outcome) {
      props["speaker_bucket"] = speakerBucket
    }
    postHogLane.capture("file_import_speakers", properties: props)
  }

  static func fileImportSpeakerOutcome(_ analysis: SpeakerAnalysis) -> String {
    switch analysis {
    case .single: return "single"
    case .labeled: return "labeled"
    case .failed: return "failed"
    case .timedOut: return "timed_out"
    }
  }

  /// `nil` on `failed`/`timed_out` — there is no valid count to report.
  static func fileImportSpeakerBucket(_ analysis: SpeakerAnalysis) -> String? {
    let count: Int
    switch analysis {
    case .single: count = 1
    case .labeled(let labeledCount, _): count = labeledCount
    case .failed, .timedOut: return nil
    }
    switch count {
    case ...1: return "1"
    case 2: return "2"
    case 3...4: return "3-4"
    default: return "5+"
    }
  }

  /// File-import durations run from seconds to multiple hours, unlike the voiced-speech
  /// buckets above — a separate scale, not a reuse of `durationBucket(_:)`.
  static func fileImportDurationBucket(_ seconds: TimeInterval) -> String {
    switch seconds {
    case ..<60: return "<1min"
    case ..<300: return "1-5min"
    case ..<900: return "5-15min"
    case ..<1800: return "15-30min"
    case ..<3600: return "30-60min"
    default: return "60min+"
    }
  }

  static func wordTimingCoverageBucket(_ coverage: ASRWordTimingCoverage?) -> String {
    guard let coverage, coverage.total > 0 else { return "none" }
    if coverage.timed == 0 { return "none" }
    if coverage.timed >= coverage.total { return "full" }
    return "partial"
  }

  // MARK: - File import turn storage (#2810, phase 3 of #2807)

  /// Shape-only telemetry for the speaker turns of a file import. `turnCount` is present
  /// only when `outcome == .stored` — every other outcome has no valid count. Since the
  /// #2851 follow-up each turn is its own cleanup part and the turns are written once at the
  /// end; `stopped` is a labeled document the user stopped mid-cleanup, written with the
  /// sections that had finished. The former `admission_refused` outcome of a second cleanup
  /// pass has no producer and is gone.
  public enum FileImportTurnsOutcome: String {
    case stored
    case stopped
    case saveFailed = "save_failed"
    case rowDeleted = "row_deleted"
    case
      noWordTimings = "no_word_timings"
    case singleNoTurns = "single_no_turns"
    /// The document's polisher could not start. Existing turn text is retained (a Clean it
    /// again keeps the previous cleanup's words); newly assembled turns remain raw.
    case polisherNotReady = "polisher_not_ready"
  }

  /// Since #2851 the turns' text comes from the ONE document cleanup by alignment, so
  /// `fallbackTurnCount` counts the turns that kept their raw words (an ambiguous speaker
  /// boundary, an unplaced passage, an emptied turn, or a passage the cleanup never
  /// reached) and `aligned_turn_count` is the rest; emitted once per import, on the
  /// alignment commit that finds the cleanup complete and the turns present.
  public func trackFileImportTurns(
    outcome: FileImportTurnsOutcome, turnCount: Int?, fallbackTurnCount: Int
  ) {
    var props: [String: Any] = ["outcome": outcome.rawValue]
    if outcome == .stored, let turnCount {
      props["turn_count"] = Self.fileImportTurnCountBucket(turnCount)
      props["fallback_turn_count"] = fallbackTurnCount
      props["aligned_turn_count"] = max(0, turnCount - fallbackTurnCount)
    }
    postHogLane.capture("file_import_turns", properties: props)
  }

  static func fileImportTurnCountBucket(_ count: Int) -> String {
    switch count {
    case ...1: return "1"
    case 2...5: return "2-5"
    case 6...20: return "6-20"
    default: return "21+"
    }
  }

  // MARK: - File import turn labels: rename, retry, displayed (#2811, phase 4 of #2807)

  /// Sibling events under the `file_import_turns_` prefix, never new fields on
  /// `file_import_turns` itself: that event fires exactly once per import from the storage
  /// pass, before any screen draws a turn, so a per-attempt or render-time fact cannot ride
  /// on it without inflating every count of it (plan §3e, chunk 4 correction). Shape only,
  /// matching `trackFileImportTurns`'s own privacy floor: never a speaker's name, never a
  /// document's text.
  ///
  /// `cancelled` is the rename popover's Escape and blank-revert paths, which share ONE
  /// cancel hook in `TurnDocumentView`; an outside click COMMITS (plan §3d) and is never a
  /// cancel.
  public enum FileImportRenameOutcome: String {
    case saved
    case failed
    case cancelled
  }

  public func trackFileImportRename(outcome: FileImportRenameOutcome) {
    postHogLane.capture("file_import_turns_rename", properties: ["outcome": outcome.rawValue])
  }

  /// `recovered` reads the row's STORED outcome after the retry's own write (per the §3
  /// Design "failure authority" correction, never the coordinator's in-memory analyzer-only
  /// property) and is true for `.single` as well as `.labeled`: those are exactly the two
  /// outcomes that clear the notice the user pressed "Try again" under. A retry that was
  /// stopped or superseded by another file emits NOTHING, since it says nothing about the
  /// analyzer; `stillFailed` is a retry that ran to its own write and left the row failed.
  public enum FileImportSpeakerRetryOutcome: String {
    case recovered
    case stillFailed = "still_failed"
  }

  public func trackFileImportSpeakerRetry(outcome: FileImportSpeakerRetryOutcome) {
    postHogLane.capture(
      "file_import_turns_retry", properties: ["outcome": outcome.rawValue])
  }

  /// Which of the two screens drew a turn view. Replaces the plan's `labels_displayed` bool:
  /// emitted by each coordinator at most once per document per screen per app launch, the
  /// first time `TurnDocumentView`'s turn branch appears for that document.
  public enum FileImportTurnsScreen: String {
    case wizard
    case history
  }

  public func trackFileImportTurnsDisplayed(screen: FileImportTurnsScreen) {
    postHogLane.capture(
      "file_import_turns_displayed", properties: ["screen": screen.rawValue])
  }

  // MARK: - File import attempt summary (#5498)

  /// One Transcribe a File ATTEMPT, summarised when it ends: how far it got and what the user
  /// did, never what was in the file. `file_import_completed` fires only after a run is
  /// admitted, so an attempt that never starts (the funnel's main question) can only be
  /// counted here. Shape only: categories, counts, flags and seconds. No file name, path,
  /// words, key or speaker name; a save is counted by the written file's extension alone.
  public struct FileImportJourneySummary: Sendable, Equatable {
    /// Why the attempt ended. A crash ends it with no row, so a missing row is never an exit.
    public enum End: String, Sendable, Equatable {
      case newFile = "new_file"
      case startOver = "start_over"
      case appExit = "app_exit"
    }

    public var end: End
    /// `file` (picker or drop) or `shared` (Share extension); nil when no file was picked.
    public var source: String?
    /// Times the screen actually appeared during the attempt (0 for a pick made off screen).
    public var screenOpens: Int
    public var fileReady: Bool
    public var uploadRefusal: String?
    /// `upload` / `setup` / `working` / `done`. Rows before #5613 also have `transcription`,
    /// `polish` and `review`, which are now pages of `setup`.
    public var furthestStep: String
    public var backMoves: Int
    /// Seconds the AI polish page was on screen (paused while the screen is closed).
    public var polishSeconds: Double
    /// What the chosen engine still needed when the user last left the AI polish page.
    public var polishBlocked: String?
    /// The user changed the import's AI Polish choice (engine or follow dictation) here.
    public var polishChangedInWizard: Bool
    public var startRequests: Int
    /// Runs admitted (the engine claimed and the settings frozen), Start and Try again.
    public var starts: Int
    /// At least one run was admitted: the funnel's Start.
    public var started: Bool { starts > 0 }
    /// File ready → the press of the first admitted Start.
    public var startSeconds: Double?
    /// At the first admitted Start: no import-only AI Polish choice was set.
    public var polishFollowsDictation: Bool?
    public var repolishes: Int
    /// The last refusal before a run was admitted (busy or unready engine, unready polisher).
    public var lastStartRefusal: String?
    public var stopped: Bool
    /// Done offered a document, the denominator for the result actions.
    public var resultAvailable: Bool
    public var copyPresses: Int
    public var savesTxt: Int
    public var savesSrt: Int
    public var savesVtt: Int
    /// `none` / `shown` / `opened`: the card that says the file is ready (#5613).
    public var finishedCard: String
    /// The recording was played on Set up or on Done (#5613).
    public var playedAudio: Bool

    public init(
      end: End, source: String?, screenOpens: Int, fileReady: Bool, uploadRefusal: String?,
      furthestStep: String, backMoves: Int, polishSeconds: Double, polishBlocked: String?,
      polishChangedInWizard: Bool, startRequests: Int, starts: Int, startSeconds: Double?,
      polishFollowsDictation: Bool?, repolishes: Int, lastStartRefusal: String?,
      stopped: Bool, resultAvailable: Bool, copyPresses: Int, savesTxt: Int, savesSrt: Int,
      savesVtt: Int, finishedCard: String, playedAudio: Bool
    ) {
      self.end = end
      self.source = source
      self.screenOpens = screenOpens
      self.fileReady = fileReady
      self.uploadRefusal = uploadRefusal
      self.furthestStep = furthestStep
      self.backMoves = backMoves
      self.polishSeconds = polishSeconds
      self.polishBlocked = polishBlocked
      self.polishChangedInWizard = polishChangedInWizard
      self.startRequests = startRequests
      self.starts = starts
      self.startSeconds = startSeconds
      self.polishFollowsDictation = polishFollowsDictation
      self.repolishes = repolishes
      self.lastStartRefusal = lastStartRefusal
      self.stopped = stopped
      self.resultAvailable = resultAvailable
      self.copyPresses = copyPresses
      self.savesTxt = savesTxt
      self.savesSrt = savesSrt
      self.savesVtt = savesVtt
      self.finishedCard = finishedCard
      self.playedAudio = playedAudio
    }

    /// The row as PostHog receives it. Optional keys are omitted when nil, never defaulted.
    /// No `$value`: seconds travel under their own `*_seconds` names.
    public var properties: [String: Any] {
      var props: [String: Any] = [
        "end": end.rawValue,
        "screen_opens": screenOpens,
        "file_ready": fileReady,
        "furthest_step": furthestStep,
        "back_moves": backMoves,
        "polish_seconds": polishSeconds,
        "polish_changed_in_wizard": polishChangedInWizard,
        "start_requests": startRequests,
        "starts": starts,
        "started": started,
        "repolishes": repolishes,
        "stopped": stopped,
        "result_available": resultAvailable,
        "copy_presses": copyPresses,
        "saves_txt": savesTxt,
        "saves_srt": savesSrt,
        "saves_vtt": savesVtt,
        "finished_card": finishedCard,
        "played_audio": playedAudio,
      ]
      if let source { props["source"] = source }
      if let uploadRefusal { props["upload_refusal"] = uploadRefusal }
      if let polishBlocked { props["polish_blocked"] = polishBlocked }
      if let startSeconds { props["start_seconds"] = startSeconds }
      if let polishFollowsDictation { props["polish_follows_dictation"] = polishFollowsDictation }
      if let lastStartRefusal { props["last_start_refusal"] = lastStartRefusal }
      return props
    }
  }

  public func trackFileImportJourney(_ summary: FileImportJourneySummary) {
    let props = summary.properties

    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "file_import_journey",
          stringProps: props.compactMapValues { $0 as? String },
          intProps: props.compactMapValues { $0 as? Int },
          doubleProps: props.compactMapValues { $0 as? Double },
          boolProps: props.compactMapValues { $0 as? Bool }))
    #endif

    postHogLane.capture("file_import_journey", properties: props)
  }

  // MARK: - Update banner (issue #343)

  public func updateBannerShown(
    version: String,
    isCritical: Bool,
    dismissedPreviously: Bool,
    secondsSinceAvailable: Int
  ) {
    postHogLane.capture(
      "update.banner_shown",
      properties: [
        "version": version,
        "is_critical": isCritical,
        "dismissed_for_version_previously": dismissedPreviously,
        "seconds_since_available": secondsSinceAvailable,
      ]
    )
  }

  public func updateBannerClicked(version: String, isCritical: Bool, secondsVisible: Int) {
    postHogLane.capture(
      "update.banner_clicked",
      properties: [
        "version": version,
        "is_critical": isCritical,
        "seconds_visible": secondsVisible,
      ]
    )
  }

  // MARK: - App relocation (issue #1451)
  //
  // Pre-update recovery stage: the app is running from a translocated /
  // read-only location that blocks Sparkle before the appcast is fetched. These
  // are deliberately NOT `update.install_*` — that name stays reserved for real
  // install-stage failures (#1447 producer-stage separation). All properties are
  // bounded, low-cardinality; no paths, usernames, or free-form strings.
  //   reason ∈ {translocated, read_only_volume}
  //   destination_scope ∈ {system_applications, user_applications}
  //   failure_class = RelocationFailure raw value

  public func updateRelocationOffered(reason: String, destinationScope: String) {
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "update.relocation_offered",
          stringProps: ["reason": reason, "destination_scope": destinationScope]))
    #endif
    postHogLane.capture(
      "update.relocation_offered",
      properties: ["reason": reason, "destination_scope": destinationScope])
  }

  public func updateRelocationAccepted(
    reason: String, destinationScope: String, attemptID: String
  ) {
    let props = [
      "reason": reason, "destination_scope": destinationScope, "attempt_id": attemptID,
    ]
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(name: "update.relocation_accepted", stringProps: props))
    #endif
    postHogLane.capture("update.relocation_accepted", properties: props)
  }

  public func updateRelocationDeclined(reason: String) {
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "update.relocation_declined", stringProps: ["reason": reason]))
    #endif
    postHogLane.capture("update.relocation_declined", properties: ["reason": reason])
  }

  public func updateRelocationFailed(
    reason: String, failureClass: String, attemptID: String, installResolution: String
  ) {
    let props = [
      "reason": reason, "failure_class": failureClass, "attempt_id": attemptID,
      "install_resolution": installResolution,
    ]
    #if DEBUG
      testEventHook?(CapturedTelemetryEvent(name: "update.relocation_failed", stringProps: props))
    #endif
    postHogLane.capture("update.relocation_failed", properties: props)
  }

  /// A usable destination copy was OBSERVED. Legitimate emission routes include
  /// the healthy child after its own health
  /// check, and the parent after an `.existingRunning` activation, which
  /// launches no child at all (#2006 §3.4a).
  public func updateRelocationCompleted(
    reason: String, destinationScope: String, attemptID: String, completionSource: String
  ) {
    let props = [
      "reason": reason, "destination_scope": destinationScope, "attempt_id": attemptID,
      "completion_source": completionSource,
    ]
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(name: "update.relocation_completed", stringProps: props))
    #endif
    postHogLane.capture("update.relocation_completed", properties: props)
  }

  public func updateRelocationRelaunched(
    reason: String, destinationScope: String, relaunchConfirmed: Bool, attemptID: String,
    installResolution: String
  ) {
    let stringProps = [
      "reason": reason, "destination_scope": destinationScope, "attempt_id": attemptID,
      "install_resolution": installResolution,
    ]
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "update.relocation_relaunched", stringProps: stringProps,
          boolProps: ["relaunch_confirmed": relaunchConfirmed]))
    #endif
    var props: [String: Any] = stringProps
    props["relaunch_confirmed"] = relaunchConfirmed
    postHogLane.capture("update.relocation_relaunched", properties: props)
  }

  /// Issue #958: a proactive launch/foreground trigger evaluated, whether it
  /// actually fired a background check, and why. Emitted on EVERY return path.
  /// Bounded cardinality: `trigger ∈ {launch, foreground}`, `fired ∈ {true,false}`,
  /// `reason ∈ {fired, cooldown, auto_checks_off, no_updater, session_in_progress}`.
  /// The non-fired cases are what the existing `update.sparkle_cycle_finished`
  /// cannot show.
  public func updateProactiveCheckTriggered(trigger: String, fired: Bool, reason: String) {
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "update.proactive_check_triggered",
          stringProps: ["trigger": trigger, "reason": reason],
          boolProps: ["fired": fired]
        ))
    #endif
    postHogLane.capture(
      "update.proactive_check_triggered",
      properties: [
        "trigger": trigger,
        "fired": fired,
        "reason": reason,
      ]
    )
  }

  public func updateSparkleDefaultShown(version: String, isCritical: Bool, reason: String) {
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "update.sparkle_default_shown",
          stringProps: ["version": version, "reason": reason],
          boolProps: ["is_critical": isCritical]
        ))
    #endif
    postHogLane.capture(
      "update.sparkle_default_shown",
      properties: [
        "version": version,
        "is_critical": isCritical,
        "reason": reason,
      ]
    )
  }

  public func updateInstallStarted(version: String, isCritical: Bool, source: String) {
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "update.install_started",
          stringProps: ["version": version, "source": source],
          boolProps: ["is_critical": isCritical]
        ))
    #endif
    postHogLane.capture(
      "update.install_started",
      properties: [
        "version": version,
        "is_critical": isCritical,
        "source": source,
      ]
    )
  }

  /// Sparkle's `SUNoUpdateError` (`SUErrors.h:41`) as `SparkleUpdateController` renders
  /// it — `"\(domain).\(code)"`. Sparkle reports "no update available" AS an error, so
  /// this code is the benign outcome, not a failure.
  ///
  /// `SparkleUpdateControllerTests.benignNoUpdateCodeMatchesSparklesOwnEnum` fails if
  /// Sparkle's own enum stops producing this exact string, because this module cannot
  /// import Sparkle to say so in types.
  public static let sparkleBenignNoUpdateErrorCode = "SUSparkleErrorDomain.1001"

  /// #1979: true for the ONE cycle shape that carries no information — the reason, the
  /// staleness bucket and the error code all agree that nothing happened and the user is
  /// already current. Measured 2026-08-12 (30d production, dev excluded): 48,943 of the
  /// event's 56,678 rows, which is **8.9% of ALL production telemetry**, emitted hourly
  /// per user forever.
  ///
  /// Everything else still emits, deliberately:
  /// - reason/bucket CONTRADICTIONS (`on_latest_version` + `patch_behind` 251 +
  ///   `minor_behind` 86 = 337 rows) — that disagreement is how #847 (Sparkle telling a
  ///   behind user they are current) would be caught recurring, so it is the case worth
  ///   the most per row.
  /// - real failures: `1005` `SURunningTranslocated` (4,144), `2001` `SUDownloadError`
  ///   (3,078), and every install/verify error.
  /// - every cycle that actually found an update.
  ///
  /// - **any check the USER asked for.** An attended "Check for Updates" from the menu or
  ///   Settings produces the identical outcome tuple, but it is an intentional user
  ///   action with a result, not background noise: someone asked a question and we
  ///   answered it. 419 rows / 248 users in 30d, 0.86% of the shape below, so keeping
  ///   them costs 0.08% of total volume and preserves the whole signal. Cloud review
  ///   caught this (PR #2037 r3764532583); the first version keyed on the OUTCOME and
  ///   ignored the TRIGGER.
  ///
  /// `checkKind` is an ALLOWLIST of the one background value, never a denylist of
  /// `user_initiated`. `SparkleUpdateController.checkKindString` (`:350`) also produces
  /// `informational` and `unrecognized`, and an unmapped future case must EMIT rather
  /// than vanish, so the unknown direction has to fail open.
  ///
  /// All four fields are checked even though `SparkleUpdateController.noUpdateReason`
  /// only returns non-nil for domain `SUSparkleErrorDomain` code `1001` (`:322`), which
  /// makes the error check redundant TODAY. They arrive here as independent parameters,
  /// so this must not silently depend on a coupling established in another module.
  static func isUninformativeUpdateCycle(
    errorCode: String?,
    noUpdateReason: String?,
    versionStalenessBucket: String,
    checkKind: String
  ) -> Bool {
    checkKind == "background"
      && errorCode == sparkleBenignNoUpdateErrorCode
      && noUpdateReason == "on_latest_version"
      && versionStalenessBucket == "on_latest"
  }

  public func updateSparkleCycleFinished(
    version: String,
    isCritical: Bool,
    source: String,
    errorCode: String?,
    noUpdateReason: String?,
    checkKind: String,
    currentAppVersion: String,
    versionStalenessBucket: String  // #1178 (Phase 9, B3): on_latest/patch/minor/major_behind.
  ) {
    // #1979: suppressed BEFORE the DEBUG hook as well as the capture, so a test observes
    // exactly what production emits rather than a shape only tests can see.
    if Self.isUninformativeUpdateCycle(
      errorCode: errorCode,
      noUpdateReason: noUpdateReason,
      versionStalenessBucket: versionStalenessBucket,
      checkKind: checkKind
    ) {
      return
    }
    #if DEBUG
      var hookStringProps: [String: String] = [
        "version": version,
        "source": source,
        "check_kind": checkKind,
        "current_app_version": currentAppVersion,
        "version_staleness_bucket": versionStalenessBucket,
      ]
      if let errorCode { hookStringProps["error_code"] = errorCode }
      if let noUpdateReason { hookStringProps["no_update_reason"] = noUpdateReason }
      testEventHook?(
        CapturedTelemetryEvent(
          name: "update.sparkle_cycle_finished",
          stringProps: hookStringProps,
          boolProps: ["is_critical": isCritical]
        ))
    #endif
    var props: [String: Any] = [
      "version": version,
      "is_critical": isCritical,
      "source": source,
      "check_kind": checkKind,
      "current_app_version": currentAppVersion,
      "version_staleness_bucket": versionStalenessBucket,
    ]
    if let errorCode { props["error_code"] = errorCode }
    if let noUpdateReason { props["no_update_reason"] = noUpdateReason }
    postHogLane.capture("update.sparkle_cycle_finished", properties: props)
  }

  // MARK: - Update stage split (#1178 Phase 9, B2)

  /// The download/verify(extract) stage breadcrumbs — finer than the cycle result, so we
  /// can see WHERE an update stalls (download_started without download_completed = stuck
  /// at download). Plain-field params (Codex r4) so the Sparkle delegate stays a thin
  /// extractor and these are unit-testable via `testEventHook`. Metadata only.
  public func updateDownloadStarted(version: String, isCritical: Bool) {
    emitUpdateStage("update.download_started", version: version, isCritical: isCritical)
  }
  public func updateDownloadCompleted(version: String, isCritical: Bool) {
    emitUpdateStage("update.download_completed", version: version, isCritical: isCritical)
  }
  public func updateVerifyStarted(version: String, isCritical: Bool) {
    emitUpdateStage("update.verify_started", version: version, isCritical: isCritical)
  }
  public func updateVerifyCompleted(version: String, isCritical: Bool) {
    emitUpdateStage("update.verify_completed", version: version, isCritical: isCritical)
  }

  private func emitUpdateStage(_ name: String, version: String, isCritical: Bool) {
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: name, stringProps: ["version": version], boolProps: ["is_critical": isCritical]))
    #endif
    postHogLane.capture(name, properties: ["version": version, "is_critical": isCritical])
  }

  public func updateInstallCompleted(version: String, isCritical: Bool, source: String) {
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "update.install_completed",
          stringProps: ["version": version, "source": source],
          boolProps: ["is_critical": isCritical]
        ))
    #endif
    postHogLane.capture(
      "update.install_completed",
      properties: [
        "version": version,
        "is_critical": isCritical,
        "source": source,
      ]
    )
  }

  public func updateInstallFailed(
    version: String,
    isCritical: Bool,
    source: String,
    errorCode: String,
    noUpdateReason: String?,
    checkKind: String,
    currentAppVersion: String
  ) {
    #if DEBUG
      var hookStringProps: [String: String] = [
        "version": version,
        "source": source,
        "error_code": errorCode,
        "check_kind": checkKind,
        "current_app_version": currentAppVersion,
      ]
      if let noUpdateReason { hookStringProps["no_update_reason"] = noUpdateReason }
      testEventHook?(
        CapturedTelemetryEvent(
          name: "update.install_failed",
          stringProps: hookStringProps,
          boolProps: ["is_critical": isCritical]
        ))
    #endif
    var props: [String: Any] = [
      "version": version,
      "is_critical": isCritical,
      "source": source,
      "error_code": errorCode,
      "check_kind": checkKind,
      "current_app_version": currentAppVersion,
    ]
    if let noUpdateReason { props["no_update_reason"] = noUpdateReason }
    postHogLane.capture("update.install_failed", properties: props)
  }

  /// Issue #1447: fires for every reportable (non-benign) Sparkle cycle
  /// abort, stage-tagged. Sibling to `updateInstallFailed` but not gated to
  /// install-stage only — this is the correctly-labeled event that
  /// `update.install_failed` was over-firing under before this fix.
  public func updateCycleFailed(
    version: String,
    isCritical: Bool,
    source: String,
    errorCode: String,
    stage: String,
    checkKind: String,
    currentAppVersion: String
  ) {
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "update.cycle_failed",
          stringProps: [
            "version": version,
            "source": source,
            "error_code": errorCode,
            "stage": stage,
            "check_kind": checkKind,
            "current_app_version": currentAppVersion,
          ],
          boolProps: ["is_critical": isCritical]
        ))
    #endif
    postHogLane.capture(
      "update.cycle_failed",
      properties: [
        "version": version,
        "is_critical": isCritical,
        "source": source,
        "error_code": errorCode,
        "stage": stage,
        "check_kind": checkKind,
        "current_app_version": currentAppVersion,
      ]
    )
  }

  public func updateInstallCancelled(version: String, isCritical: Bool, source: String) {
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "update.install_cancelled",
          stringProps: ["version": version, "source": source],
          boolProps: ["is_critical": isCritical]
        ))
    #endif
    postHogLane.capture(
      "update.install_cancelled",
      properties: [
        "version": version,
        "is_critical": isCritical,
        "source": source,
      ]
    )
  }

  // #2066: `updateWatchdogFired` (`update.watchdog_fired`) was deleted here.
  //
  // This one was WIRED first and then reverted, which is worth recording because
  // the reasoning that justified wiring it was wrong in a way that reads
  // plausible. The 5s watchdog in `UpdateAvailabilityService.triggerInstall()` is
  // real and does fire, so an event on it looked like a dropped call site.
  //
  // It is not a failure signal. `SparkleUpdateController.swift:484` deliberately
  // does NOT call `noteResolved` on cycle-finish, because that callback fires on
  // cancel, skip, error and install-on-quit-scheduled alike — so the watchdog is
  // the DESIGNED path for all of them, including an ordinary user pressing
  // Cancel. `noteResolved` has no production caller at all. An event here would
  // therefore have counted routine user behaviour as "Sparkle went silent", and
  // its name would have asserted the opposite of what it measured. Caught by
  // cloud review on PR #2069; the premise went unchecked because the watchdog
  // was read without grepping what does and does not resolve it.
  //
  // The outcomes it would have conflated are ALREADY carried by
  // `update.sparkle_cycle_finished` (`error_code`, `no_update_reason` — 4007 is
  // user-cancelled). The only thing that event cannot show is a cycle that never
  // finished at all, and isolating that needs a JOIN, not a second timer-based
  // counter — which is also the shape the founder rejected on #955.
  //
  // If the fleet-level update-failure question is ever picked up, it starts from
  // that join and from #955, not from re-adding this.

  /// Why a telemetry flush was requested. Carried on `telemetry.flush_requested`.
  /// `.updateInstall` = the Sparkle pre-relaunch flush. `.appTerminate` = the
  /// normal-quit best-effort flush (Telemetry Bible Phase 1 / #1170). A crash-time
  /// reason is intentionally absent — native crash handlers can't safely do async
  /// network, so crash flush is documented-infeasible, not wired.
  public enum FlushReason: String {
    case updateInstall = "update_install"
    case appTerminate = "app_terminate"
    // #1451: the original process is about to terminate after handing off to the
    // relocated copy. Non-blocking; unsent events persist to disk and deliver
    // from the relaunched instance.
    case relocation = "relocation"
  }

  /// Late-bound context for a flush, supplied by a provider closure (mirrors
  /// `SentryBreadcrumb.audioEnvironmentProvider`). Plain already-collected data
  /// only — the provider must not await, take locks, or query Core Audio.
  public struct FlushContext: Sendable {
    public let activeRecording: Bool
    public let appPhase: String
    /// #2787: the last transcription stage the take in flight reached, and how
    /// long ago (ms). Nil when no take is between stop and text. A graceful quit
    /// during `transcribing` then says WHICH step it was on; a force-quit cannot
    /// reach here at all, which is what the persisted checkpoint is for.
    public let lastStage: String?
    public let stageAgeMs: Int?
    public init(
      activeRecording: Bool, appPhase: String, lastStage: String? = nil, stageAgeMs: Int? = nil
    ) {
      self.activeRecording = activeRecording
      self.appPhase = appPhase
      self.lastStage = lastStage
      self.stageAgeMs = stageAgeMs
    }
  }

  /// Supplies `active_recording` / `app_phase` for every flush without coupling
  /// this sink to AppKit/pipeline types. Wired once at launch from the live
  /// recording state; nil only in unit tests / before launch wiring, in which
  /// case `flushTelemetry` falls back to `(false, "unknown")` and logs a DEBUG
  /// warning so the fallback is never a silent production steady state.
  public var flushContextProvider: (@MainActor () -> FlushContext)?

  /// Telemetry Bible Phase 4 (#1173): drained synchronously at the START of every
  /// flush so a debounced `settings.changed` delta still pending inside its
  /// coalescing window (a setting changed <1 s before quit / update-relaunch) is
  /// captured to PostHog's disk-backed queue before this flush schedules delivery.
  /// Wired once by the composition root to `SettingsChangeTelemetry.flush()`; nil
  /// in unit tests / before launch wiring (harmless no-op).
  public var onBeforeFlush: (@MainActor () -> Void)?

  /// Best-effort, non-blocking flush. Used before a Sparkle relaunch, before the
  /// relocation handoff and on normal termination. Queues `telemetry.flush_requested`
  /// (carrying `reason`, `active_recording`, `app_phase`) and then PostHog `flush()`
  /// on the PostHog lane behind every earlier capture (#4930); it never waits for
  /// the disk write. Only committed termination waits, through `drainForTermination`,
  /// for a bounded time. PostHog `flush()` only schedules async
  /// delivery — it exposes no delivery result
  /// (G3 is not observable app-side, and nothing app-side watches delivery
  /// health: the worker that carried that heartbeat was retired with #1838,
  /// and a dead app surfaces through Sentry rather than through telemetry
  /// volume).
  public func flushTelemetry(reason: FlushReason) {
    // #1173: drain any pending debounced settings delta first, so a change made
    // just before quit/relaunch is captured within this flush (queued on the PostHog lane ahead
    // of the marker, #4930).
    onBeforeFlush?()

    let context: FlushContext
    if let provided = flushContextProvider?() {
      context = provided
    } else {
      context = FlushContext(activeRecording: false, appPhase: "unknown")
      #if DEBUG
        Task {
          await AppLogger.shared.log(
            "flushTelemetry: context provider not wired — using fallback "
              + "(active_recording=false, app_phase=unknown)",
            level: .debug, category: "Telemetry")
        }
      #endif
    }

    var properties: [String: Any] = [
      "reason": reason.rawValue,
      "active_recording": context.activeRecording,
      "app_phase": context.appPhase,
    ]
    var stringProps = ["reason": reason.rawValue, "app_phase": context.appPhase]
    var intProps: [String: Int] = [:]
    // #2787: omit-when-nil, so absence means "no take between stop and text".
    if let lastStage = context.lastStage {
      properties["last_stage"] = lastStage
      stringProps["last_stage"] = lastStage
    }
    if let stageAgeMs = context.stageAgeMs {
      properties["stage_age_ms"] = stageAgeMs
      intProps["stage_age_ms"] = stageAgeMs
    }
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: "telemetry.flush_requested",
          stringProps: stringProps, intProps: intProps,
          boolProps: ["active_recording": context.activeRecording]))
    #endif
    postHogLane.capture("telemetry.flush_requested", properties: properties)
    postHogLane.flush()
  }

  /// #4930: waits, at most `timeout`, until every PostHog call queued before it (earlier
  /// capture attempts, the quit marker, the flush request) has run on the lane. That confirms
  /// the SDK calls finished, not that every event was stored: the SDK can still filter or evict
  /// an event or fail its disk write, as before. Only committed termination calls this
  /// (`applicationWillTerminate`, which cannot be refused); every other flush stays non-blocking.
  /// The SDK work runs on the lane, never on the waiting thread. On timeout it returns `false`
  /// and quit continues; calls still queued may be lost. Two seconds matches the quit-time model
  /// release limit (`TranscribeCppProcessExit.timeout`), which runs next in the same quit.
  @discardableResult
  package func drainForTermination(timeout: Duration = .seconds(2)) -> Bool {
    let done = DispatchSemaphore(value: 0)
    postHogLane.async { done.signal() }
    // Clamped so an oversized package caller value cannot overflow the conversion.
    let parts = min(max(timeout, .zero), .seconds(60)).components
    let nanoseconds = Int(parts.seconds) * 1_000_000_000 + Int(parts.attoseconds / 1_000_000_000)
    return done.wait(timeout: .now() + .nanoseconds(nanoseconds)) == .success
  }

  // MARK: - Custom Words v2 (Phase 8a — distributed event backfill, bible §14.1)
  //
  // Privacy: NEVER include term strings, alias strings, or any contact-derived
  // data in these events. Only counts, booleans, category labels, latency
  // buckets. Bible §14.3.

  // #2972: `customWordsPropagatorBroadcast` (`custom_words.propagator_broadcast`,
  // Phase 0 #640) was deleted here. It fired two rows per custom-words change
  // (one per lane): 10,975 production rows from 235 installs in the 30 days to
  // 2026-09-15, and nothing read it (no worker, script, or saved insight). The
  // question it answered, whether a broadcast reaches both consumers, is a
  // property `CustomWordsPropagatorTests` owns.

  // #2066: `customWordsAfmAliasFilled` (`custom_words.afm_alias_filled`) was
  // deleted here. Its doc named a real producer — `WordSuggestionService
  // .suggest(for:)` after the degeneration filter — which made it read like a
  // call site dropped by accident. It was not: that producer lives in
  // `EnviousWisprPostProcessing`, which cannot import this module under the
  // dependency-direction guard, and the emitter never had a legal caller. The
  // deferral is recorded at the producer itself
  // (`WordSuggestionService.runSuggestion`).
  //
  // Wiring it needs a telemetry callback injected across that module boundary,
  // or a widened return type — `runSuggestion` currently collapses "degenerated"
  // and "threw" into the same `nil`, so a caller in an importing module cannot
  // reconstruct `degenerated` either. Both are design changes, not a missing
  // line, and belong to #620 Phase 8 rather than to a telemetry cleanup.

  /// Phase 2 (#638) — fired by `WordCorrectionStep.process(...)` after a
  /// successful correction batch. Single summary event per process() call;
  /// per-replacement breakdown deferred to full Phase 8 (bible v1.3 will note
  /// this scope reduction). `latencyBucket` quantizes wall-clock duration.
  public func customWordsReplacementBatch(
    replacementCount: Int,
    vocabSize: Int,
    hadPackTerm: Bool,
    hadUserTerm: Bool,
    hadBuiltinTerm: Bool,
    latencyBucket: String
  ) {
    postHogLane.capture(
      "custom_words.replacement_applied",
      properties: [
        "replacement_count": replacementCount,
        "vocab_size": vocabSize,
        "had_pack_term": hadPackTerm,
        "had_user_term": hadUserTerm,
        "had_builtin_term": hadBuiltinTerm,
        "latency_bucket": latencyBucket,
      ]
    )
  }

  /// #657 (2026-05-05) — fired by `TextProcessingRunner` when the
  /// `WordCorrectionStep` exceeds its 3-second `maxDuration` cap and the
  /// corrector result is discarded. Properties expanded from the prior
  /// vocab-only shape so dashboards can slice cap-trips by input size.
  public func customWordsTimeoutFired(
    vocabSize: Int,
    elapsedMs: Double,
    inputChars: Int
  ) {
    postHogLane.capture(
      "custom_words.timeout_fired",
      properties: [
        "vocab_size": vocabSize,
        "elapsed_ms": elapsedMs,
        "input_chars": inputChars,
      ]
    )
  }

  // MARK: - Learn from edits (#996 §4; seven emitters: the watcher's three
  // (skipped, observation_ended, judged) and the auto-learn coordinator's four
  // (added, undo_shown, undone, save_failed), per the 2026-09-21 plan §3.1.)
  //
  // Counts, durations and closed enums only. No pasted text, no edited text, no
  // word, no bundle id, no exception text: the boundary is the network
  // (`sentry-operations.md` RULE: telemetry-privacy-boundary). The watcher's
  // three carry the paste's `take_id` (#3105, founder 2026-09-26: capture
  // coverage per app), the join key to that take's `dictation.completed`, whose
  // `target_app` names the destination; the learn rows themselves still name no app. Every enum below
  // is `CaseIterable` so the payload test can enumerate the vocabulary, and
  // every emitter has a registry row (`scripts/telemetry-emitter-registry.txt`).
  // The producers are `ObservedCorrectionWatcher` and
  // `LearnedCorrectionCoordinator`. Every plan §3.2 skip reason is COUNTED and emitted; the
  // volume question is answered once, by `TelemetryVolumePolicy`, which samples
  // `learn_skipped` and stamps the weight. Emission never runs inside the
  // synchronous paste callback; the watcher emits from its deferred task.

  /// Whether a learning event reached PostHog is decided by `TelemetryVolumePolicy`;
  /// these helpers only describe what happened.
  package enum LearnFromEditsTelemetry {
    /// `custom_words.learn_skipped.reason` (plan §3.2, in gate order).
    package enum SkipReason: String, Sendable, CaseIterable {
      case toggleOff = "toggle_off"
      case watchActive = "watch_active"
      /// #5556 (retired emission #5791): kept in the closed enum for historical telemetry compatibility.
      case screenSpelling = "screen_spelling"
      case modelUnavailable = "model_unavailable"
      case destinationMismatch = "destination_mismatch"
      case secureField = "secure_field"
      case noFocusedElement = "no_focused_element"
    }

    /// `app_class`: how the destination exposes text, never which app it is.
    package enum AppClass: String, Sendable, CaseIterable {
      /// A native AppKit/SwiftUI text element.
      case native
      /// An Electron/Chromium host that needed `AXManualAccessibility`.
      case manualAccessibility = "manual_accessibility"
      /// A browser (`BrowserAddressBarDetector` family).
      case browser
      case other
    }

    /// The runtime arm that answered. One value since #5673: every row is the bundled
    /// `DictionaryJudge`'s, and `judge_revision` says which one. Rows of older app versions
    /// also say `rules` or `afm`.
    package enum Arm: String, Sendable, CaseIterable {
      case classifier
    }

    /// `learn_judged.outcome`: a verdict, or the bypass kind
    /// (`CorrectionJudgeBypass`), so a bypass is never counted as "all false".
    package enum JudgeOutcome: String, Sendable, CaseIterable {
      case verdict
      case unavailable
      case deadline
      case cancelled
      case malformed

      package init(_ outcome: CorrectionJudgeOutcome) {
        switch outcome {
        case .verdict: self = .verdict
        case .bypass(let kind):
          switch kind {
          case .unavailable: self = .unavailable
          case .deadline: self = .deadline
          case .cancelled: self = .cancelled
          case .malformed: self = .malformed
          }
        }
      }
    }

    /// `learn_save_failed.reason`: fixed tokens, never the human message
    /// (the Quick Add rule). What the auto-learn save can refuse or fail
    /// (2026-09-21 plan §3.1 failure table): an alias owned by another word,
    /// an existing target that vanished before the write landed, or a write
    /// that did not land.
    package enum SaveFailure: String, Sendable, CaseIterable {
      case aliasOwnedElsewhere = "alias_owned_elsewhere"
      case targetGone = "target_gone"
      case vocabularyWriteFailed = "vocabulary_write_failed"
    }

    /// `learn_added.state` (auto-learn, 2026-09-21 plan §3.1 step 11): what
    /// the immediate save did to the vocabulary. A restored built-in counts
    /// as an existing word.
    package enum AddedState: String, Sendable, CaseIterable {
      case existingWord = "existing_word"
      case newWord = "new_word"
      case packOverride = "pack_override"
    }

    /// `learn_undone.kind`: what the pill had offered to undo.
    package enum UndoKind: String, Sendable, CaseIterable {
      case added
      case updated
    }

    /// `learn_undone.outcome`: `undone` restored the exact pre-save state;
    /// `already_changed` found the live word edited meanwhile and wrote
    /// nothing; `failed` is a refused or silent non-write.
    package enum UndoOutcome: String, Sendable, CaseIterable {
      case undone
      case alreadyChanged = "already_changed"
      case failed
    }

    /// `learn_added.via` / `learn_undone.via` (#3975): how the pair was
    /// learned. `repeat` is a pair the judge refused, fixed again the same
    /// way in a later dictation and learned without asking the judge.
    /// `repeat_look_alike` (#5281) is a fix of a DIFFERENT misheard word that
    /// looks like one the judge refused or the user said no to, to the same
    /// word, in a later dictation, learned without asking the judge.
    /// `screen` (#5556) is a name that the window on screen fixed in the pasted text.
    /// `accent` (#5716) is a hand fix that only added a name's letter marks, learned without the judge.
    package enum LearnVia: String, Sendable, CaseIterable {
      case judge
      case `repeat`
      case repeatLookAlike = "repeat_look_alike"
      case screen
      case accent
    }

    /// `learn_undone.memory` / `learn_refused_by_user.result` (#3975): what
    /// the learning memory now holds for the pair after the user's "no".
    /// `watching` after the first no, `blocked` after the second. Sent only
    /// when the memory write committed; otherwise the key is omitted.
    package enum UndoMemory: String, Sendable, CaseIterable {
      case watching
      case blocked
    }

    /// `learn_refused_by_user.source` (#3975): which user act said "no".
    package enum RefusalSource: String, Sendable, CaseIterable {
      case undo
      case deleteWord = "delete_word"
      case removeSoundAlike = "remove_sound_alike"
    }
  }

  private func emitLearnEvent(_ name: String, _ props: [String: Any]) {
    #if DEBUG
      testEventHook?(
        CapturedTelemetryEvent(
          name: name,
          stringProps: props.compactMapValues { $0 as? String },
          intProps: props.compactMapValues { $0 as? Int },
          doubleProps: props.compactMapValues { $0 as? Double },
          boolProps: props.compactMapValues { $0 as? Bool }))
      testRawPropertiesHook?(name, props)
    #endif
    postHogLane.capture(name, properties: props)
  }

  /// A paste the watcher did not observe, and why (every §3.2 reason counts).
  package func learnSkipped(reason: LearnFromEditsTelemetry.SkipReason, takeID: String? = nil) {
    var props: [String: Any] = ["reason": reason.rawValue]
    if let takeID { props["take_id"] = takeID }
    emitLearnEvent("custom_words.learn_skipped", props)
  }

  /// One watched paste ended. `settledBursts` is how many settled snapshots
  /// were taken (0, 1 or 2); `durationMs` is paste to end. `unfinishedEdits`
  /// counts runs the candidate filter withheld from the judge as deletion-only
  /// half-typed fixes (#3105), a count only, never the text.
  package func learnObservationEnded(
    reason: PastedRegionEndReason, settledBursts: Int,
    appClass: LearnFromEditsTelemetry.AppClass, durationMs: Int, unfinishedEdits: Int,
    takeID: String? = nil, regionDetail: PastedRegionEndDetail? = nil
  ) {
    var props: [String: Any] = [
      "reason": reason.rawValue, "settled_bursts": settledBursts,
      "app_class": appClass.rawValue, "duration_ms": durationMs,
      "unfinished_edits": unfinishedEdits,
    ]
    if let takeID { props["take_id"] = takeID }
    // #3105: why the watch lost the text, counts only (which landmark, hits,
    // the field's rows, the landmark's shape; or edit distance over the rewrite budget).
    if let region = regionDetail?.region {
      props["region_side"] = region.side
      props["region_hits"] = region.hits
      props["value_rows"] = region.valueRows
      props["needle_distinct_units"] = region.distinctUnits
      props["needle_longest_run"] = region.longestRun
    }
    if let ratio = regionDetail?.editBudgetRatio { props["edit_budget_ratio"] = ratio }
    emitLearnEvent("custom_words.learn_observation_ended", props)
  }

  /// One judge call. `candidates` were sent, `accepted` passed both gates (a
  /// "correction" verdict and, on weak evidence, the higher score, #3101); on a
  /// bypass `accepted` is 0 and `outcome` names the bypass. `evidence` is
  /// `strong` or `weak`, how the watch knew the edit was finished; no text, no score.
  /// `judgeRevision` is the model that was asked (#5673).
  package func learnJudged(
    arm: LearnFromEditsTelemetry.Arm, outcome: LearnFromEditsTelemetry.JudgeOutcome,
    candidates: Int, accepted: Int, latencyMs: Int, takeID: String? = nil,
    evidence: SettleEvidence, judgeRevision: String
  ) {
    var props: [String: Any] = [
      "arm": arm.rawValue, "outcome": outcome.rawValue, "candidates": candidates,
      "accepted": accepted, "latency_ms": latencyMs, "evidence": evidence.rawValue,
      "judge_revision": judgeRevision,
    ]
    if let takeID { props["take_id"] = takeID }
    emitLearnEvent("custom_words.learn_judged", props)
  }

  /// An auto-learn save that could not complete: refused before writing, or a
  /// write the post-write reread did not find.
  package func learnSaveFailed(reason: LearnFromEditsTelemetry.SaveFailure) {
    emitLearnEvent("custom_words.learn_save_failed", ["reason": reason.rawValue])
  }

  /// A judged or repeated correction was saved and proven on disk
  /// (auto-learn). Emitted only after the post-write reread finds the word; a
  /// refused or silent non-write is `learnSaveFailed` instead.
  package func learnAdded(
    state: LearnFromEditsTelemetry.AddedState, via: LearnFromEditsTelemetry.LearnVia
  ) {
    emitLearnEvent(
      "custom_words.learn_added", ["state": state.rawValue, "via": via.rawValue])
  }

  /// The Undo pill was admitted to the overlay: the only measure that a saved
  /// word actually offered Undo (a refused admission saves without one).
  package func learnUndoShown() {
    emitLearnEvent("custom_words.learn_undo_shown", [:])
  }

  /// Undo was pressed. `outcome` says whether the exact pre-save state landed.
  /// `memory` is nil (key omitted) unless the outcome is `undone` AND the
  /// learning memory committed the user's "no" (#3975).
  package func learnUndone(
    kind: LearnFromEditsTelemetry.UndoKind, outcome: LearnFromEditsTelemetry.UndoOutcome,
    via: LearnFromEditsTelemetry.LearnVia, memory: LearnFromEditsTelemetry.UndoMemory?
  ) {
    var props: [String: Any] = [
      "kind": kind.rawValue, "outcome": outcome.rawValue, "via": via.rawValue,
    ]
    if let memory { props["memory"] = memory.rawValue }
    emitLearnEvent("custom_words.learn_undone", props)
  }

  /// The user said "no" to a learned pair and the learning memory committed
  /// it (#3975): Undo, deleting a learned word, or removing a learned
  /// sound-alike. Never sent when the memory write did not land.
  package func learnRefusedByUser(
    source: LearnFromEditsTelemetry.RefusalSource, result: LearnFromEditsTelemetry.UndoMemory
  ) {
    emitLearnEvent(
      "custom_words.learn_refused_by_user",
      ["source": source.rawValue, "result": result.rawValue])
  }

  /// A pair the user blocked was refused before learning (#3975): once per
  /// distinct blocked pair per watched paste. `takeID` is the paste's take
  /// when it had one; never pair text or a pair key.
  package func learnBlockedSeen(takeID: String?) {
    var props: [String: Any] = [:]
    if let takeID { props["take_id"] = takeID }
    emitLearnEvent("custom_words.learn_blocked_seen", props)
  }

  // MARK: - Other audio while dictating (#1413, folded onto the terminal row)

  /// Writes the hold's facts into the take's open entry keyed strictly by `takeID` so they
  /// ride on that take's `dictation.terminal` row. Nil `takeID` or an already-closed take is
  /// a no-op returning nil, never falling back to a sibling take and never emitting a new row.
  @discardableResult
  public func recordOtherAudioTake(_ facts: OtherAudioTerminalFacts, takeID: String?) -> String? {
    guard let takeID else { return nil }
    let wrote = takeStages.update(takeID: takeID) { entry in
      if var existing = entry.otherAudio {
        existing.merge(facts)
        entry.otherAudio = existing
      } else {
        entry.otherAudio = facts
      }
    }
    return wrote ? takeID : nil
  }

  /// #3105: the learned-word check's counts for `takeID`, carried on that take's
  /// `dictation.terminal` row. A take with no open entry (recovery, file import, a
  /// closed take) records nothing: never a second row, never a fabricated value.
  public func recordLearnedCheck(takeID: String, facts: LearnedCheckTerminalFacts) {
    takeStages.update(takeID: takeID) { $0.learnedCheck = facts }
  }

  /// #5716: the places of `takeID` that only gained a name's letter marks. They are written after
  /// the learned-word check has recorded its counts.
  public func recordLearnedAccents(takeID: String, applied: Int) {
    takeStages.update(takeID: takeID) { $0.learnedCheck?.accentApplied = applied }
  }

  /// The media half settles later; update ONLY the take that carried the summary.
  public func updateOtherAudioMedia(
    takeID: String, media: String, failure: String? = nil, route: String? = nil,
    adapterFailure: String? = nil
  ) {
    takeStages.update(takeID: takeID) {
      $0.otherAudio?.media = media
      if let failure { $0.otherAudio?.failure = failure }
      if let route { $0.otherAudio?.mediaRoute = route }
      if let adapterFailure { $0.otherAudio?.adapterFailure = adapterFailure }
    }
  }

  // MARK: - Silent-mic notice (#4841, folded onto the terminal row)

  /// Records that the pill accepted a silent-mic notice of `level` for `takeID`; keeps the
  /// highest level seen (`strong` outranks `calm`). Zero new rows: it folds onto that take's
  /// `dictation.terminal` through the take ledger, by the explicit take ID. A take with no open
  /// entry records nothing.
  public func recordSilentMicNotice(takeID: String, strong: Bool) {
    takeStages.update(takeID: takeID) {
      if strong || $0.silentMicNotice == nil { $0.silentMicNotice = strong ? "strong" : "calm" }
    }
  }

  /// Records that a displayed silent-mic notice on `takeID` was cleared because sound returned.
  public func recordSilentMicCleared(takeID: String) {
    takeStages.update(takeID: takeID) { $0.silentMicCleared = true }
  }

  /// #5606: records that `takeID` ended in exact zeros: when they started, from the start of the
  /// recording, and how long they lasted until stop. Zero new rows, as above.
  public func recordFinalSilence(takeID: String, startMs: Int, lengthMs: Int) {
    takeStages.update(takeID: takeID) {
      $0.finalSilence = FinalSilenceTerminalFacts(startMs: startMs, lengthMs: lengthMs)
    }
  }

  /// #5622: marks `takeID` as a take that recorded while its freed model loaded. Zero new rows.
  public func recordReloadedDuringCapture(takeID: String) {
    takeStages.update(takeID: takeID) { $0.reloadedDuringCapture = true }
  }

  // MARK: - Fast Bluetooth Mode (#5416)

  /// Folds the mode's facts onto that take's `dictation.terminal` row. Zero new rows. False
  /// when the take has no open entry, so the caller keeps its counts for the next take.
  public func recordFastBluetooth(takeID: String, facts: FastBluetoothTerminalFacts) -> Bool {
    takeStages.update(takeID: takeID) { $0.fastBluetooth = facts }
  }

  // MARK: - Memory level (#5646)

  /// Folds the memory level onto that take's `dictation.terminal` row (`memory_pressure`). Zero
  /// new rows. A take with no open entry records nothing. Reader: #5646, whether a warning-level
  /// message is worth it (share of warning takes, and their polish timeout rate).
  package func recordTakeMemoryPressure(takeID: String, level: String) {
    takeStages.update(takeID: takeID) { $0.memoryPressure = level }
  }

  // MARK: - EG-1 language naming (#3111)

  /// Records which instruction EG-1's named-language prompt selected for this take, onto the
  /// take's terminal row. Zero new rows: it folds onto `dictation.terminal` through the take
  /// ledger. A take with no open entry (closed, evicted, or never opened) records nothing. Closed
  /// vocabulary, metadata only. Reader: the #3111 follow-up query, joined to
  /// `dictation.completed` (cleanup language) and `llm.polish_*` (outcome) on `take_id`.
  package func recordPolishLanguageHint(takeID: String, hint: String) {
    takeStages.update(takeID: takeID) { $0.polishLanguageHint = hint }
  }

  // MARK: - AI polish setup (#3438)

  /// Records the confirmed unfinished AI polish setup that skipped this take's polish onto the
  /// take's terminal row (`polish_setup_problem`, M1). Zero new rows: it folds onto
  /// `dictation.terminal` through the take ledger, by the explicit take ID, before that row
  /// closes. A take with no open entry (closed, evicted, never opened) records nothing. Closed,
  /// provider-free vocabulary. Reader: setup-blocked takes per day by tag.
  public func recordPolishSetupProblem(takeID: String, tag: PolishSetupProblemTag) {
    takeStages.update(takeID: takeID) { $0.polishSetupProblem = tag.rawValue }
  }

  /// #3988: this take was the recovery take for an outside stop of `engine`'s server child
  /// `generation`; folds onto the take's terminal row with the take's own polish result. Zero
  /// new rows. A take with no open entry writes nothing.
  public func recordOutsideStopRecovery(
    takeID: String, engine: String, generation: Int, memoryPressure: String, polishResult: String
  ) {
    takeStages.update(takeID: takeID) {
      $0.outsideStopRecovery = OutsideStopRecoveryTerminalFacts(
        engine: engine, generation: generation, memoryPressure: memoryPressure,
        polishResult: polishResult)
    }
  }

  // MARK: - Record-start VAD stage markers (#1780, folded #2958)

  /// The record-start boundaries below light the previously dark interval between
  /// `dictation.invoked` and `dictation.completed`. #1780 crashed inside the first
  /// VAD chunk and had to be reconstructed from crash-dump thread states
  /// because nothing in that window was observable in a release build.
  ///
  /// #2958: they no longer emit PostHog rows of their own. Each boundary keeps its
  /// Sentry breadcrumb (`RecordStartTelemetrySink`, the crash-local sequence) and
  /// writes the take's `TakeStageSummary`, which `dictationTerminal` carries as the
  /// `vad_*` fields. The three rows were 366k events a month, 20% of everything, on
  /// takes that reached a terminal anyway; the fleet question they answered ("where
  /// do recordings normally reach") is now `dictation.terminal.vad_stage_reached`.
  ///
  /// A call with no `takeID`, or for a take that was never accepted or is already
  /// closed, writes nothing. `package` (not `public`) — no external product needs them.

  /// VAD readiness evaluation returned, immediately before monitor entry.
  /// `modelReused` is snapshotted BEFORE preparation by the caller: read after,
  /// every successful preparation would report as reuse.
  package func dictationVADPreparationCompleted(
    backend: String,
    inputRoute: String,
    ready: Bool,
    modelReused: Bool,
    /// #1846: which dictation this VAD work belongs to. Nil writes nothing.
    takeID: String? = nil
  ) {
    guard let takeID else { return }
    takeStages.update(takeID: takeID) { summary in
      summary.stageReached = max(summary.stageReached, .prepared)
      summary.backend = backend
      summary.inputRoute = inputRoute
      summary.ready = ready
      summary.modelReused = modelReused
    }
  }

  /// Immediately BEFORE the first `SilenceDetector.processChunk` await.
  package func dictationFirstVADChunkStarted(
    backend: String,
    inputRoute: String,
    monitorToFirstChunkMs: Double,
    /// #1846: which dictation this VAD work belongs to. Nil writes nothing.
    takeID: String? = nil
  ) {
    guard let takeID else { return }
    takeStages.update(takeID: takeID) { summary in
      summary.stageReached = max(summary.stageReached, .firstChunkStarted)
      summary.backend = backend
      summary.inputRoute = inputRoute
      summary.monitorToFirstChunkMs = monitorToFirstChunkMs
    }
  }

  /// Immediately AFTER that await returns. `first_chunk_started` reached with
  /// `first_chunk_completed` absent is the diagnostic: it localises a failure to
  /// first-chunk processing, which contains the CoreML path #1780 died in.
  package func dictationFirstVADChunkCompleted(
    backend: String,
    inputRoute: String,
    chunkProcessingLatencyMs: Double,
    shouldStop: Bool,
    /// #1846: which dictation this VAD work belongs to. Nil writes nothing.
    takeID: String? = nil
  ) {
    guard let takeID else { return }
    takeStages.update(takeID: takeID) { summary in
      summary.stageReached = max(summary.stageReached, .firstChunkCompleted)
      summary.backend = backend
      summary.inputRoute = inputRoute
      summary.firstChunkLatencyMs = chunkProcessingLatencyMs
      summary.firstChunkShouldStop = shouldStop
    }
  }
}

// MARK: - Latency bucket helper (Phase 8a)

/// Quantize a wall-clock latency into a coarse bucket for telemetry.
/// Buckets are chosen to surface the heart-path 10ms boundary.
public enum LatencyBucket {
  public static func of(milliseconds: Double) -> String {
    switch milliseconds {
    case ..<1: return "under_1ms"
    case 1..<5: return "1_to_5ms"
    case 5..<10: return "5_to_10ms"
    case 10..<25: return "10_to_25ms"
    case 25..<50: return "25_to_50ms"
    case 50..<100: return "50_to_100ms"
    default: return "over_100ms"
    }
  }
}

/// #4528 §3.8: the closed vocabularies of the new onboarding events. Values are closed by TYPE
/// (enums, the app's own lists, or a caller-built projection), never by a text filter.
public enum OnboardingTelemetry {
  public enum Entry: String, Sendable, CaseIterable { case forward, back, resume }

  public enum ChoiceKind: String, Sendable, CaseIterable {
    case language, speech, polish
    case cloudProvider = "cloud_provider"
    case cloudModel = "cloud_model"
    case key
  }

  public enum ModelKind: String, Sendable, CaseIterable { case speech, polish }

  public enum DownloadResult: String, Sendable, CaseIterable { case ok, failed, cancelled }

  /// Plan §3.8: the only values `onboarding.film_finished` may carry.
  public enum FilmResult: String, Sendable, CaseIterable { case watched, skipped, replayed }

  public enum BlockedReason: String, Sendable, CaseIterable {
    case keyCheckFailed = "key_check_failed"
    case diskShort = "disk_short"
    case downloadFailed = "download_failed"
    /// The engine owner's warm-up failed (the old onboarding's reason name, reused).
    case warmupFailed = "warmup_failed"
    /// The picked local polish model is installed but its owner reports a failed load (#4528
    /// D4a.2, plan §7).
    case polishFailed = "polish_failed"
  }

  /// What happened with a cloud key on Setup's key step: an outcome, never the key.
  public enum KeyOutcome: String, Sendable, CaseIterable {
    case saved
    case checkPassed = "check_passed"
    case checkFailed = "check_failed"
    case skipped
  }

  /// A polish model value AFTER the settings-telemetry redaction policy (a recognised cloud id or
  /// `custom`, `apple-intelligence`, `none`). Services cannot apply that policy (it lives in AppKit,
  /// `SettingsProjection.model(provider:id:list:)`), so the only way to build one is to say so at
  /// the call site.
  public struct ProjectedModel: Sendable, Equatable {
    public let value: String
    public init(projectedBySettingsTelemetry value: String) { self.value = value }
  }

  /// One Setup choice, typed per kind.
  public enum Choice: Sendable, Equatable {
    case language(LanguageMode)
    case speech(ASRBackendType)
    /// A Setup polish id (`SetupRules.registeredPolish`), `off` or `cloud`; anything else reads `other`.
    case polish(String)
    /// Cloud providers only; any other provider reads `other`.
    case cloudProvider(LLMProvider)
    case cloudModel(ProjectedModel)
    case key(KeyOutcome)

    public var kind: ChoiceKind {
      switch self {
      case .language: .language
      case .speech: .speech
      case .polish: .polish
      case .cloudProvider: .cloudProvider
      case .cloudModel: .cloudModel
      case .key: .key
      }
    }

    public var value: String {
      switch self {
      case .language(let mode): OnboardingTelemetry.languageValue(mode)
      case .speech(let engine): engine.rawValue
      case .polish(let id): OnboardingTelemetry.polishValue(id)
      case .cloudProvider(let provider):
        CloudModelMemory.cloudProviders.contains(provider) ? provider.rawValue : "other"
      case .cloudModel(let projected): projected.value
      case .key(let outcome): outcome.rawValue
      }
    }
  }

  /// A model Setup downloads, typed.
  public enum DownloadModel: Sendable, Equatable {
    case speech(ASRBackendType)
    /// A local polish pick id (`SetupRules.registeredPolish`); anything else reads `other`.
    case polish(String)

    public var kind: ModelKind {
      switch self {
      case .speech: .speech
      case .polish: .polish
      }
    }

    public var id: String {
      switch self {
      case .speech(let engine): engine.rawValue
      case .polish(let pick): OnboardingTelemetry.polishValue(pick)
      }
    }
  }

  /// The polish model in the completion summary: a local pick (registered id, else `other`), or
  /// the AppKit projection for everything else (cloud, Apple Intelligence, off).
  public enum PolishModel: Sendable, Equatable {
    case local(String)
    case projected(ProjectedModel)

    public var id: String {
      switch self {
      case .local(let pick): OnboardingTelemetry.polishValue(pick)
      case .projected(let projected): projected.value
      }
    }
  }

  /// The Setup summary `onboarding.completed` gains.
  public struct CompletionSummary: Sendable, Equatable {
    public var polishProvider: LLMProvider
    public var polishModel: PolishModel
    public var speechModel: ASRBackendType
    /// nil when agreement is unknown (e.g. an interrupted completion restored after relaunch).
    public var followedAllRecommendations: Bool?
    public var languageMode: LanguageMode
    public var rulesVersion: String
    /// nil when no film result was recorded (e.g. a completion restored after relaunch); the
    /// summary then says `not_shown`. Skip practice plays the film too (#4528, 2026-11-13).
    public var filmResult: FilmResult?
    /// #4845: the person chose Skip ahead for the polish model they kept (Practice ran with basic
    /// cleanup while it downloaded). nil when unknown.
    public var polishDeferred: Bool?
    /// #4845: this visit's Skip ahead summary; nil off the Setup path.
    public var skipAhead: SkipAheadVisitSummary?

    public init(
      polishProvider: LLMProvider, polishModel: PolishModel, speechModel: ASRBackendType,
      followedAllRecommendations: Bool?, languageMode: LanguageMode, rulesVersion: String,
      filmResult: FilmResult?, polishDeferred: Bool? = nil,
      skipAhead: SkipAheadVisitSummary? = nil
    ) {
      self.polishProvider = polishProvider
      self.polishModel = polishModel
      self.speechModel = speechModel
      self.followedAllRecommendations = followedAllRecommendations
      self.languageMode = languageMode
      self.rulesVersion = rulesVersion
      self.filmResult = filmResult
      self.polishDeferred = polishDeferred
      self.skipAhead = skipAhead
    }
  }

  /// #4845 D-H: one Setup window visit's Skip ahead outcome, carried on the visit's own end row
  /// (`onboarding.completed` or `onboarding.abandoned`), so every offered visit is counted by its
  /// end row. Metadata only: never editor text.
  public struct SkipAheadVisitSummary: Sendable, Equatable {
    /// The visit key also carried by this visit's `onboarding.skip_ahead` rows.
    public var visit: String
    /// This visit showed the Skip ahead card.
    public var offered: Bool
    /// Seconds from the offer to the first practice take verified in the expected editor in this
    /// visit; nil when no offer, or no verified delivery in this visit.
    public var offerToFirstDeliverySeconds: Double?

    public init(visit: String, offered: Bool, offerToFirstDeliverySeconds: Double?) {
      self.visit = visit
      self.offered = offered
      self.offerToFirstDeliverySeconds = offerToFirstDeliverySeconds
    }

    /// The row properties: `skip_ahead_offered` always, the delivery time when known.
    public var properties: [String: Any] {
      var props: [String: Any] = [
        "skip_ahead_offered": offered,
        "setup_visit_id": OnboardingTelemetry.boundedIdentifier(visit),
      ]
      if let seconds = offerToFirstDeliverySeconds {
        props["offer_to_first_delivery_seconds"] = seconds
      }
      return props
    }
  }

  /// #4845: what happened to Getting ready's Skip ahead offer in one Setup visit.
  public enum SkipAheadAction: String, Sendable, Equatable, CaseIterable {
    case offered
    case skipped
    case keptWaiting = "kept_waiting"
    /// The polish model became ready while the offer was up, before any skip.
    case downloadWon = "download_won"
  }

  /// #4845: the time-left estimate as a coarse bucket; `unknown` when there was none.
  public static func secondsLeftBucket(_ seconds: Double?) -> String {
    guard let seconds, seconds >= 0 else { return "unknown" }
    switch seconds {
    case ..<60: return "lt_1m"
    case ..<180: return "1_3m"
    case ..<600: return "3_10m"
    default: return "gt_10m"
    }
  }

  /// `auto`, or a language code the app supports; anything else reads `other`.
  public static func languageValue(_ mode: LanguageMode) -> String {
    switch mode {
    case .auto: return "auto"
    case .locked(let code): return LanguageTypes.isSupported(code) ? code.lowercased() : "other"
    }
  }

  /// A polish id from the app's own list (or `off`/`cloud`); anything else reads `other`.
  public static func polishValue(_ id: String) -> String {
    if id == "off" || id == "cloud" || SetupRules.registeredPolish[id] != nil { return id }
    return "other"
  }

  /// SYNTAX ONLY, for values from a caller-owned closed vocabulary (Setup step names, film scene
  /// names, the rules version): ASCII letters, digits and `._-:`, 1-64 characters, else `invalid`.
  /// It is not a privacy boundary and must never be the only check on a value a person chose.
  public static func boundedIdentifier(_ raw: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-:"))
    guard !raw.isEmpty, raw.count <= 64,
      raw.unicodeScalars.allSatisfy({ allowed.contains($0) && $0.isASCII })
    else { return "invalid" }
    return raw
  }

  /// Download size as a coarse bucket (never exact bytes).
  public static func bytesBucket(_ bytes: Int64?) -> String {
    guard let bytes, bytes >= 0 else { return "unknown" }
    let mb = Double(bytes) / 1_000_000
    switch mb {
    case ..<100: return "lt_100mb"
    case ..<500: return "100_500mb"
    case ..<1000: return "500mb_1gb"
    default: return "gte_1gb"
    }
  }
}

/// The closed vocabularies of `audio.core_audio_read_stuck` (#4021).
package enum CoreAudioReadTelemetry {
  /// Which lane read: the device snapshot, or the click-time microphone-choice check; and
  /// (#4601) on the audio-unit lane, the microphone start, its release, or a check of it.
  package enum Read: String, Sendable, CaseIterable {
    case deviceSnapshot = "device_snapshot"
    case choiceValidation = "choice_validation"
    case microphoneStart = "microphone_start"
    case microphoneRelease = "microphone_release"
    case microphoneProbe = "microphone_probe"
  }

  package enum Phase: String, Sendable, CaseIterable {
    case timedOut = "timed_out"
    case recovered
  }

  /// #4934: `release_step` on a `microphone_release` row.
  package enum ReleaseStep: String, Sendable, CaseIterable {
    case notStarted = "not_started"
    case listenerRemoval = "listener_removal"
    case stop, uninitialize, dispose, cleanup, unknown
  }

  /// #4934: `open_outcome` on a `microphone_start` `recovered` row.
  package enum OpenOutcome: String, Sendable, CaseIterable {
    case opened, failed
  }

  /// #4934: `open_step` on a `microphone_start` `recovered` row (closed vocabulary, zero UIDs).
  package enum OpenStep: String, Sendable, CaseIterable {
    case findComponent = "find_component"
    case instanceNew = "instance_new"
    case enableInput = "enable_input"
    case disableOutput = "disable_output"
    case setDevice = "set_device"
    case queryNativeFormat = "query_native_format"
    case nativeFormat = "native_format"
    case converter
    case streamFormat = "stream_format"
    case setCallback = "set_callback"
    case initialize
    case start
    case noMicrophoneFound = "no_microphone_found"
    case ioStoppedAbnormally = "io_stopped_abnormally"
    case other
  }
}
