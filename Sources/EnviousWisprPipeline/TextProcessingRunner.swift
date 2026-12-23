import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprPostProcessing
import EnviousWisprServices
import Foundation

/// Result of running the text processing chain.
@MainActor
internal struct TextProcessingRunResult {
  let context: TextProcessingContext
  /// The polish notice, if any: its text is surfaced to the user as lastPolishError and its
  /// tone decides the completion warning (#3142).
  let polishNotice: PolishNotice?
  /// The notice's text, for readers that only show it.
  var polishError: String? { polishNotice?.text }
  /// #3438: what this take's polish met, for a live take with a frozen setup only.
  var polishTakeOutcome: PolishTakeOutcome? = nil
  /// #4353 D9: the cloud setup the polish step met, typed, for EVERY caller (Transcribe a File
  /// runs with no take probe). Independent of the error surface policy and of the notice text.
  var cloudSetupOutcome: CloudPolishSetupOutcome? = nil
}

/// #4353 D9: what a cloud polish step found about its own setup, with the provider and the
/// model the step asked for (its entry snapshot). Machine meaning only; the words live with
/// each surface.
public enum CloudPolishSetupOutcome: Sendable, Equatable {
  /// A cloud provider with no model chosen: nothing was asked, so it is a bypass.
  case noModelChosen(provider: LLMProvider)
  /// The provider answered that the chosen model does not exist: an attempt that failed.
  case modelUnavailable(provider: LLMProvider, model: String)
}

/// #3438: the live take's AI polish setup, handed to one run. Recovery and file import pass
/// none, so they classify nothing and record nothing.
@MainActor
struct PolishSetupTakeProbe {
  let takeID: String
  let context: PolishSetupTakeContext
  /// The app's verdict: does this evidence confirm an unfinished setup for `context`?
  let classify: @MainActor (PolishSetupEvidence) -> PolishSetupProblemTag?
  /// Writes the confirmed problem on the take's terminal row, before the row closes.
  let recordTerminalProblem: @MainActor (String, PolishSetupProblemTag) -> Void
  let now: @MainActor () -> ContinuousClock.Instant
}

/// Runs the post-ASR chain, including deterministic correction, learned-word checking,
/// cleanup, and polish in the order supplied by `LimbSteps`.
///
/// Does NOT own step instances. Steps are passed in by the pipeline, which retains
/// ownership across the timeout await.
/// The runner owns the execution algorithm: ordering, timeout, cancellation,
/// failure continuation (heart & limbs), and CORRECTION_DEBUG logging. It also
/// SEEDS the context once before any step runs: the resolved language (#2614) and
/// the per-take spelling inputs (#3124), so every step reads one frozen answer.
///
/// Phase G1+G2: error-surface dispatch reads `step.errorSurfacePolicy` instead
/// of matching `step.name == "LLM Polish"`, and the log sink is injectable via
/// `PipelineLogging` so tests can verify side effects without disk reads.
@MainActor
internal final class TextProcessingRunner {

  static func stepTimingLine(name: String, milliseconds: Double, ran: Bool) -> String {
    "StepTiming: step=\(name) ms=\(ran ? String(format: "%.1f", milliseconds) : "0") ran=\(ran)"
  }

  /// Per-step timeout-executor seam (#784, 2026-05-18). Production default
  /// delegates to `withThrowingTimeout`; tests inject a deterministic fake
  /// that decides per call whether to run the operation or throw
  /// `TimeoutError`. Specialized to `TextProcessingContext` because the
  /// runner only ever times out step operations of that return type.
  ///
  /// REVIEWED_OK(#827): this pre-existing guard is covered by the injected
  /// executor tests and surfaces `TimeoutError` into the normal limb-failed
  /// continuation path.
  typealias TimeoutExecutor = @MainActor (
    Double,
    @escaping @MainActor () async throws -> TextProcessingContext
  ) async throws -> TextProcessingContext

  /// Telemetry seam (#945) mirroring `timeoutExecutor`. Production default
  /// delegates to `SentryBreadcrumb.captureError`; `RecoveryTextProcessor`
  /// injects a no-op so crash-recovery polish failures stay silent, and tests
  /// inject a spy. Fire-and-forget / non-throwing, so a capture can never break
  /// the limb-failure continuation (heart & limbs). The trailing `String?` is the
  /// fingerprint discriminator (#945): `.classified(reason)` bridges every reason
  /// to one `NSError` code, so the reason tag must split the Sentry issue.
  typealias CaptureError = @MainActor (
    any Error, SentryBreadcrumb.ErrorCategory, String, [String: Any]?, [String: String], String?
  ) -> Void

  /// Durable, non-alerting record of a LIVE attempted-polish failure (#1446),
  /// mirroring `captureError`. Production leaves a Sentry breadcrumb and emits the
  /// counted `llm.polish_failed` event; `RecoveryTextProcessor` injects a no-op
  /// (the same reason `captureError` is no-op'd there — this is a live-only
  /// metric, #945); tests inject a spy. Fire-and-forget / non-throwing, so
  /// telemetry can never break the limb-failure continuation (heart & limbs).
  ///
  /// Fires on EVERY live attempted-polish failure, both channels — unlike
  /// `captureError`, which fires only for the regression-capable subset. That
  /// asymmetry is what lets a test assert "the durable record exists AND no alert
  /// fired." Parameters: provider, model, reason tag, isTimeout.
  /// `takeID` (#1846) is the LIVE in-flight take, not the concluded one: polish runs
  /// before the session terminal, so the frozen `lastTakeID` would still be nil here
  /// (or hold the PREVIOUS take). Same key, different read point from the completion
  /// events, and swapping them would mislabel one family or the other.
  /// #5394: the last value is which OpenAI credential the polish used; nil for other providers.
  typealias RecordPolishFailed = @MainActor (
    String, String, String, Bool, String?, String?, OpenAIAuthMode?
  ) -> Void

  /// Durable record that AI polish produced no accepted output under an
  /// explicit skip contract (#1055, #1271, #1305, #1448) — the AFM
  /// context-window skips, EG-1 bypasses, the Ollama readiness preflight, the
  /// too-short bypass, and the AFM language/drift trio. Includes both
  /// pre-attempt bypasses and post-generation rejection (`outputLanguageDrift`);
  /// distinct from `llm.polish_failed` (attempted and threw). Parameters:
  /// provider, skip reason — both sourced from `PolishSkipReason`.
  /// The last parameter (#4473) is the invocation's frozen EG-1 size, nil for every other
  /// provider and for an EG-1 take whose size this build does not know.
  typealias RecordPolishSkipped = @MainActor (String, String, String?, String?) -> Void

  /// Every POLISH telemetry seam the runner owns, as ONE value (#1446).
  ///
  /// The point is `silent`. Crash recovery must emit no polish telemetry (#945: a
  /// live-only metric), and when the runner had a single `captureError` seam the
  /// caller expressed that by passing one no-op closure. Adding a second seam
  /// quietly broke that: a caller could silence one and leave the other live, with
  /// nothing to catch it. Bundling them means `silent` is the single place that
  /// answers "what does silence mean," and the memberwise initializer forces any
  /// FUTURE seam to be named there before this file compiles.
  ///
  /// So the bug class is not tested for; it is unwritable. (`recordPolishSkipped`
  /// is the third seam, found by the cloud reviewer on PR #1460 while it was still
  /// calling `TelemetryService.shared` directly — proof the trap is real.)
  ///
  /// NOT in here, deliberately: `customWordsTimeoutFired` (#657). That is a
  /// custom-words performance metric, not polish telemetry, and #945's live-only
  /// decision is scoped to polish. A recovered take whose word-correction step
  /// blows its cap SHOULD still report it.
  struct TelemetrySeams {
    let captureError: CaptureError
    let recordPolishFailed: RecordPolishFailed
    let recordPolishSkipped: RecordPolishSkipped

    /// Production: alerting Sentry events plus the counted `llm.polish_*` events.
    static let live = TelemetrySeams(
      captureError: { error, category, stage, extra, tags, fingerprintDetail in
        // Row 5 (#1525 PR J-1): the seam stays generic (a raw `URLError` from
        // cloud polish is a proven, genuinely-reachable non-conforming value)
        // — normalize before calling the narrowed `SentryBreadcrumb.captureError`.
        SentryBreadcrumb.captureError(
          SentryCaptureBoundaryError.normalizingGenerationFailure(error),
          category: category, stage: stage, extra: extra, tags: tags,
          fingerprintDetail: fingerprintDetail)
      },
      recordPolishFailed: { provider, model, reason, isTimeout, takeID, modelSize, openAIAuth in
        // Sibling of LLMPolishStep's "LLM polish started" / "LLM polish completed"
        // crumbs; the distinct wording keeps this trail entry legible next to
        // theirs (they also carry `model`).
        SentryBreadcrumb.add(
          stage: "polish",
          message: "LLM polish attempt failed (\(reason)); continuing with deterministic text",
          data: ["provider": provider, "model": model, "is_timeout": isTimeout]
        )
        TelemetryService.shared.polishFailed(
          provider: provider, model: model, reason: reason, isTimeout: isTimeout,
          takeID: takeID, modelSize: modelSize, openAIAuth: openAIAuth?.rawValue)
      },
      recordPolishSkipped: { provider, reason, takeID, modelSize in
        TelemetryService.shared.polishSkipped(
          provider: provider, reason: reason, takeID: takeID, modelSize: modelSize)
      })

    /// Crash recovery (#945, #1446): a recovered take still returns its
    /// `polishError`, but the runner emits no live-polish telemetry.
    ///
    /// This preset silences only runner-owned seams. `RecoveryTextProcessor`
    /// separately constructs `LLMPolishStep` with the step's own `.silent`
    /// preset so its breadcrumbs, captures, limb metric, and skip event are
    /// also silent during recovery (#1461) — this was a real gap, closed by
    /// giving `LLMPolishStep` the identical `.live`/`.silent` shape this type
    /// already has.
    static let silent = TelemetrySeams(
      captureError: { _, _, _, _, _, _ in },
      recordPolishFailed: { _, _, _, _, _, _, _ in },
      recordPolishSkipped: { _, _, _, _ in })
  }

  /// #5537 seam: bring the take's bundled model up within `seconds` and report how long it
  /// took, or nil when the budget ran out first. Tests inject both answers without waiting.
  typealias LoadExecutor = @MainActor (Double, any EGOneLeaseProviding) async -> Duration?

  /// What the live take's bundled model load did (#5537).
  private enum TakeModelLoad: Equatable {
    case finished(Duration)
    /// The load did not finish inside its limit. `polishWaiting`: the take was to be polished.
    case gaveUp(polishWaiting: Bool)
  }

  /// #5537: the longest a take that gets no polish (too short, or too long for the window)
  /// waits for the model, only for its word check (itself capped at 1.2 s). Every wake
  /// measured on a free Mac was under it: 2.3 to 3.5 s (#3853), 2.8 to 2.9 s on the 16 GB
  /// test Mac (#5537). A load past it is left to finish and the check is skipped.
  private static let wordCheckOnlyLoadLimit: Double = 4

  private let logger: any PipelineLogging
  private let loadExecutor: LoadExecutor
  /// #5646: samples memory pressure once for a live take that reaches bundled polish work.
  private let recordTakeMemory: @MainActor (_ takeID: String) -> Void
  private let timeoutExecutor: TimeoutExecutor
  /// #2614 language-recogniser seam, mirroring `DictationLanguageResolver.resolve`'s
  /// own `identify` parameter. Production is the real recogniser; a test injects a
  /// fixed answer for the boundary cases real output cannot reproducibly land on
  /// (an abstention whose top hypothesis sits at exactly 0.50).
  private let languageIdentifier: (String) -> (language: String, confidence: Double)?
  private let captureError: CaptureError
  private let recordPolishFailed: RecordPolishFailed
  private let recordPolishSkipped: RecordPolishSkipped

  init(
    logger: any PipelineLogging = AppLoggerAdapter(),
    telemetry: TelemetrySeams = .live,
    languageIdentifier: @escaping (String) -> (language: String, confidence: Double)? =
      DictationLanguageResolver.identify,
    loadExecutor: @escaping LoadExecutor = { seconds, runtime in
      let start = ContinuousClock.now
      let load: @MainActor @Sendable () async -> Void = { await runtime.loadForTake() }
      // `withDeadline` returns at the budget without waiting for a late restart or load.
      guard await withDeadline(seconds: seconds, operation: { await load() }) != nil
      else { return nil }
      return ContinuousClock.now - start
    },
    recordTakeMemory: @escaping @MainActor (_ takeID: String) -> Void = { takeID in
      guard let level = SystemMemoryPressure.current() else { return }
      TelemetryService.shared.recordTakeMemoryPressure(takeID: takeID, level: level.rawValue)
    },
    timeoutExecutor: @escaping TimeoutExecutor = { seconds, op in
      // nonisolated(unsafe) bridges @MainActor `op` to withThrowingTimeout's
      // @Sendable contract. Safety: op is @MainActor and its return value
      // (TextProcessingContext) is Sendable, so when op runs inside the
      // task group's child task and returns to the parent, the result
      // crosses isolation safely. This is the SOLE nonisolated(unsafe) in the
      // runner: it quarantines the @MainActor-to-@Sendable impedance inside this
      // executor seam (swift-patterns timing-seam-shapes) rather than widening
      // Core's withThrowingTimeout. (#827 PR-8)
      nonisolated(unsafe) let unsafeOp = op
      return try await withThrowingTimeout(seconds: seconds) {
        try await unsafeOp()
      }
    }
  ) {
    self.logger = logger
    self.captureError = telemetry.captureError
    self.recordPolishFailed = telemetry.recordPolishFailed
    self.recordPolishSkipped = telemetry.recordPolishSkipped
    self.languageIdentifier = languageIdentifier
    self.loadExecutor = loadExecutor
    self.recordTakeMemory = recordTakeMemory
    self.timeoutExecutor = timeoutExecutor
  }

  private static func seconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
  }

  /// #4473: the polish step's frozen model picks the learned-word checker. No polish step is
  /// "no polish"; a step that names no runnable model (an EG-1 size this build does not know)
  /// gets no checker. Bounded: this runs outside the timed step, so its cap cannot cover it.
  private static func learnedChecker(
    _ learnedStep: LearnedWordCheckStep, steps: [any TextProcessingStep], language: String?
  ) async -> LearnedWordCheckerSelection? {
    let polishStep = steps.first { $0 is LLMPolishStep } as? LLMPolishStep
    if let selectedModel = polishStep.map(\.polishModelID) ?? .singleModel(for: .none) {
      return await learnedStep.boundedSelection(for: selectedModel, language: language)
    }
    return LearnedWordCheckerSelection(absence: .engineHasNoChecker)
  }

  /// #5537: whether this take's polish will ask the model. A stopped engine has no endpoint to
  /// tell its window, so its text counts as fitting.
  private static func polishWillAsk(
    _ polishStep: LLMPolishStep, _ runtime: any EGOneLeaseProviding,
    _ context: TextProcessingContext
  ) async -> Bool {
    guard polishStep.shortnessSkipMessage(context) == nil else { return false }
    // A text too long for the window is skipped whole.
    guard let endpoint = await runtime.activeEndpoint() else { return true }
    return !LLMPolishStep.exceedsLocalWindow(context.text, contextTokens: endpoint.contextTokens)
  }

  /// #5537: the take's bundled engine when `step` is about to ask it, else nil: the polish that
  /// will run, or a learned-word check with questions (EG-1 and S1-mini check with their own model).
  private static func runtimeToLoad(
    for step: any TextProcessingStep, _ context: TextProcessingContext, _ polishStep: LLMPolishStep
  ) async -> (any EGOneLeaseProviding)? {
    guard let runtime = polishStep.takeModelRuntime else { return nil }
    if let learnedStep = step as? LearnedWordCheckStep {
      return learnedStep.hasQuestions(context) ? runtime : nil
    }
    guard step is LLMPolishStep, await polishWillAsk(polishStep, runtime, context) else {
      return nil
    }
    return runtime
  }

  /// #5537: loads the take's bundled model inside the polish step's own budget, or inside
  /// `wordCheckOnlyLoadLimit` when the take gets no polish. The app is told first that the take
  /// is polishing, so the pill and Escape behave as they do during polish.
  private func loadTakeModel(
    _ runtime: any EGOneLeaseProviding, for polishStep: LLMPolishStep,
    _ context: TextProcessingContext
  ) async -> TakeModelLoad {
    // Before the load, so the level is what the take met, not what the model made of it.
    if let takeID = context.takeID { recordTakeMemory(takeID) }
    polishStep.onWillProcess?()
    let polishWaiting = await Self.polishWillAsk(polishStep, runtime, context)
    let budget = Self.seconds(polishStep.maxDuration(for: context))
    let limit = polishWaiting ? budget : min(budget, Self.wordCheckOnlyLoadLimit)
    let spent = await loadExecutor(limit, runtime)
    let logger = self.logger
    let line =
      "TakeModelLoad: ms=\(String(format: "%.0f", spent.map { Self.seconds($0) * 1000 } ?? limit * 1000)) gave_up=\(spent == nil) polish=\(polishWaiting)"
    Task { await logger.log(line, level: .info, category: "PipelineTiming") }
    return spent.map { .finished($0) } ?? .gaveUp(polishWaiting: polishWaiting)
  }

  func run(
    rawText: String,
    /// #2614: what the caller knows about the language before reading the text.
    /// Resolved ONCE here, through the same ladder the cursor-insertion repair
    /// uses, and frozen into the context so every step reads one answer. The
    /// alternative — each step resolving for itself — meant two recogniser calls
    /// per take and two answers that could disagree.
    evidence: LanguageEvidence,
    targetAppName: String?,
    steps: [any TextProcessingStep],
    /// One take's full vocabulary, set before any step can suspend. Nil keeps
    /// direct runner callers on their existing per-step lane behavior.
    frozenCorrectorVocabulary: CorrectorVocabulary? = nil,
    fixLearnedWords: Bool = true,
    /// #3438: the live take's frozen AI polish setup. Nil for recovery, file import and direct
    /// callers: they classify and record nothing.
    polishSetup: PolishSetupTakeProbe? = nil,
    claimsPaste: Bool = true,
    translationTarget: DictationTranslationTarget? = nil,
    /// #1846: the live in-flight take. Frozen into the context below so every
    /// emission in this chain names the same dictation even if the session state
    /// moves on mid-chain.
    takeID: String? = nil
  ) async throws -> TextProcessingRunResult {
    var context = await makeContext(
      rawText: rawText, evidence: evidence, targetAppName: targetAppName, steps: steps,
      frozenCorrectorVocabulary: frozenCorrectorVocabulary, fixLearnedWords: fixLearnedWords,
      takeID: takeID)
    context.requestedTranslationTarget = translationTarget
    return try await run(
      context: context, steps: steps, polishSetup: polishSetup, claimsPaste: claimsPaste)
  }

  /// Seeds once from the FULL chain, even when a caller will execute it in stages. Language,
  /// protected spelling and checker selection must not be recomputed between those stages.
  func makeContext(
    rawText: String, evidence: LanguageEvidence, targetAppName: String?,
    steps: [any TextProcessingStep], frozenCorrectorVocabulary: CorrectorVocabulary? = nil,
    fixLearnedWords: Bool = true, takeID: String? = nil
  ) async -> TextProcessingContext {
    // No surrounding text: the chain has no caret window. The repair path
    // resolves again later with one, and the two share one floor and one
    // precedence ladder, so a disagreement is a difference in INPUT only.
    let resolution = DictationLanguageResolver.resolve(
      lockedLanguage: evidence.lockedLanguage,
      engineDetectsLanguage: evidence.engineDetectsLanguage,
      engineReportedLanguage: evidence.engineReportedLanguage,
      text: rawText,
      // #3111: EG-1 names a language only when the TEXT agrees with any lock or
      // engine answer, so the text is read on those rungs too. Still one
      // recogniser call per take.
      identifyTextOnAllPaths: true,
      identify: languageIdentifier)
    var context = TextProcessingContext(text: rawText, language: resolution.language)
    let wordCorrection = steps.lazy.compactMap { $0 as? WordCorrectionStep }.first
    context.fixLearnedWords = fixLearnedWords
    context.frozenCorrectorVocabulary = frozenCorrectorVocabulary?.forLearnedFixes(fixLearnedWords)
    if !fixLearnedWords, context.frozenCorrectorVocabulary == nil {
      context.frozenCorrectorVocabulary = wordCorrection?.correctorVocabulary.forLearnedFixes(false)
    }
    context.languageSource = resolution.source
    context.languageConfidenceBucket = resolution.confidenceBucket
    context.englishRulesVetoed = resolution.englishVeto
    context.learnLanguage = resolution.learnLanguage
    context.textLanguage = resolution.textLanguage
    context.targetAppName = targetAppName
    context.takeID = takeID
    // #3124: seeded here, before the loop, so a spelling pass that times out cannot lose them
    // (the runner keeps the INPUT context on failure) and both passes read one set.
    context.englishSpelling = evidence.englishSpelling
    if let vocabulary = context.frozenCorrectorVocabulary ?? wordCorrection?.correctorVocabulary {
      context.spellingProtectedWords = BritishSpellingConverter.protectedWords(fromUserWordsIn: vocabulary)
      // #5620: a saved address is evidence only while the Dictionary is on.
      if wordCorrection?.wordCorrectionEnabled == true {
        context.savedAddresses = Set(
          vocabulary.terms.filter { $0.source == .user }
            .compactMap { SavedEmailAddress($0.canonical)?.address })
      }
    }
    // #5537: a live take picks its checker inside the chain, after the model it would ask is
    // loaded (`run(context:)`). Import and recovery pick it once, here.
    if takeID == nil,
      let learnedStep = steps.first(where: { $0 is LearnedWordCheckStep })
        as? LearnedWordCheckStep,
      learnedStep.isEnabled(for: context)
    {
      context.frozenLearnedWordChecker = await Self.learnedChecker(
        learnedStep, steps: steps, language: resolution.language)
    }
    let logger = self.logger
    Task {
      await logger.log(
        "CORRECTION_DEBUG [RAW ASR] \(rawText)",
        level: .info, category: "CorrectionDebug"
      )
    }

    return context
  }

  /// Executes only the supplied stage, retaining the complete context and original step instances.
  /// Notices describe this stage; raw entry still runs the full chain in one call. In particular,
  /// continuation never labels prepared text as RAW ASR or selects a checker a second time.
  func run(
    context initialContext: TextProcessingContext, steps: [any TextProcessingStep],
    polishSetup: PolishSetupTakeProbe? = nil,
    claimsPaste: Bool = true
  ) async throws -> TextProcessingRunResult {
    var context = initialContext
    var polishNotice: PolishNotice?
    var cloudSetupOutcome: CloudPolishSetupOutcome?
    // #3438: set once, at the moment the polish step's result is classified; never rewritten.
    var polishTakeOutcome: PolishTakeOutcome?
    // `observedAt` is where the evidence was observed (`observationStamp`), never when the
    // result reached this point: an error travels here after its observation, and a repair
    // confirmed meanwhile must stay newer than it.
    func settlePolishOutcome(
      _ result: PolishTakeResult, _ evidence: PolishSetupEvidence?,
      observedAt: ContinuousClock.Instant, keyReadAt: ContinuousClock.Instant? = nil,
      observation: LLMPolishStep.SetupObservation? = nil
    ) {
      guard let probe = polishSetup else { return }
      // The app confirms evidence for the take's FROZEN provider, now, before the terminal row
      // closes; a later repair or acknowledgement cannot change what this take met.
      let tag = evidence.flatMap { probe.classify($0) }
      if let tag { probe.recordTerminalProblem(probe.takeID, tag) }
      // #3988: the stop evidence the step froze at its miss, carried as-is. Only a
      // not-ready skip is a miss; any result keeps the recovery attribution.
      polishTakeOutcome = PolishTakeOutcome(
        takeID: probe.takeID, context: probe.context, result: result, evidence: evidence,
        setupProblem: tag, observedAt: observedAt, keyReadAt: keyReadAt,
        outsideStopMiss: evidence == .localEngineNotReady ? observation?.outsideStopMiss : nil,
        outsideStopMissedAt: observation?.outsideStopMissedAt,
        outsideStopRecovery: observation?.outsideStopRecovery)
    }

    let logger = self.logger
    // #5537: a live take loads its bundled model here, once, after its words exist and only
    // before a step that will ask it. Nothing loads it at the key press, where the load ran
    // beside the capture and lost words on a full Mac.
    var takeLoad: TakeModelLoad?
    let takePolishStep = steps.lazy.compactMap { $0 as? LLMPolishStep }.first

    for step in steps {
      let stepName = step.name
      guard step.isEnabled(for: context) else {
        if step is LLMPolishStep, let probe = polishSetup {
          settlePolishOutcome(.notRequested, nil, observedAt: probe.now())
        }
        Task {
          await logger.log(
            Self.stepTimingLine(name: stepName, milliseconds: 0, ran: false),
            level: .info, category: "Pipeline")
        }
        continue
      }
      if context.takeID != nil {
        if takeLoad == nil, let takePolishStep,
          let runtime = await Self.runtimeToLoad(for: step, context, takePolishStep)
        {
          takeLoad = await loadTakeModel(runtime, for: takePolishStep, context)
        }
        // Picked after the load: a stopped engine has no endpoint to pick (#5537).
        if let learnedStep = step as? LearnedWordCheckStep,
          context.frozenLearnedWordChecker == nil
        {
          // No check request after a load gave up: it would start another load.
          if case .gaveUp? = takeLoad {
            context.frozenLearnedWordChecker = LearnedWordCheckerSelection(
              absence: .serverUnavailable)
          } else {
            context.frozenLearnedWordChecker = await Self.learnedChecker(
              learnedStep, steps: steps, language: context.language)
          }
        }
      }
      let input = context
      let stepStart = CFAbsoluteTimeGetCurrent()
      // #1770: the context-aware form. Five steps inherit the default, which
      // returns their fixed `maxDuration`; LLM polish scales with the text it
      // is about to process, because its cost does. `input` is already the
      // exact context that will be handed to `process(_:)` below, so the
      // budget and the work can never disagree about what is being measured.
      let stepBudget = step.maxDuration(for: input)
      var budgetSeconds = Self.seconds(stepBudget)
      // #5537: the polish budget covers the load the take waited for, so a take waits no
      // longer for cleanup than before.
      if step is LLMPolishStep, case .finished(let spent)? = takeLoad {
        budgetSeconds = max(0, budgetSeconds - Self.seconds(spent))
      }
      let loadGaveUp = takeLoad == .gaveUp(polishWaiting: true)
      // #1055: snapshot the polish provider BEFORE the await, so failure
      // attribution in the catch block below reads a value fixed at dispatch
      // rather than mutable post-await state. Mirrors the step's own entry
      // snapshot of `provider` and the `stepName` snapshot above.
      //
      // #1770 note: an earlier version of this comment justified the snapshot
      // by saying PipelineSettingsSync can change `llmProvider` mid-flight. It
      // cannot — that case is an explicit no-op there, and the value is frozen
      // per recording. The snapshot is kept because attribution should not
      // depend on an invariant held in another file, not because a live writer
      // exists.
      let polishProviderAtStart = (step as? LLMPolishStep)?.llmProvider
      // #945: snapshot the attempted model alongside the provider, pre-await. On
      // failure `context.llmModel` is never stamped (set only on success,
      // LLMPolishStep.swift), so the step snapshot is the only reliable source of
      // the model the failed attempt actually used.
      let polishModelAtStart = (step as? LLMPolishStep)?.llmModel
      // #4473: the frozen EG-1 size, snapshotted with the provider. A skip or failure of an
      // EG-1 take reports it; nil for another provider or a size this build does not know.
      let polishSizeAtStart = (step as? LLMPolishStep)?.polishModelID?.size?.rawValue
      func sizeForTelemetry(_ provider: LLMProvider) -> String? {
        provider == .egOne ? polishSizeAtStart : nil
      }
      // #3438: stamped before the await, so it precedes everything the step observes.
      let polishObservedAt = step is LLMPolishStep ? polishSetup?.now() : nil
      var stepElapsedMs = 0.0
      // #5005: what this dispatch's Ollama polish reported it sends as a translation target,
      // nil until the step reports (a local model reports nil). Per dispatch, never shared.
      let ollamaAdmission = TranslationAdmissionSlot()
      do {
        context = try await timeoutExecutor(budgetSeconds) {
          // #5537: a load that used the whole budget is a polish that did not answer in time,
          // with the same reason and fallback text as an EG-1 timeout. A take the word check
          // made too short to polish keeps its ordinary skip.
          if let polish = step as? LLMPolishStep, loadGaveUp,
            polish.shortnessSkipMessage(input) == nil
          {
            polish.beginUnaskedTake()
            throw TimeoutError(seconds: budgetSeconds)
          }
          if let polish = step as? LLMPolishStep, polishProviderAtStart == .ollama {
            return try await polish.process(
              input, reportTranslationAdmission: { ollamaAdmission.target = $0 })
          }
          return try await step.process(input)
        }
        if let polishObservedAt {
          // A too-short dictation returns the step's bypassed context: no model was asked.
          let result: PolishTakeResult =
            context.polishWasBypassed && context.llmProvider == nil ? .bypassed : .polished
          settlePolishOutcome(
            result, nil,
            observedAt: Self.observationStamp(
              evidence: nil, result: result, step: step as? LLMPolishStep,
              fallback: polishObservedAt),
            keyReadAt: (step as? LLMPolishStep)?.setupObservation.requestStartedAt,
            observation: (step as? LLMPolishStep)?.setupObservation)
        }
        let stepMs = (CFAbsoluteTimeGetCurrent() - stepStart) * 1000
        stepElapsedMs = stepMs
        let inputText = input.polishedText ?? input.text
        let outputText = context.polishedText ?? context.text
        let changed = inputText != outputText
        Task {
          await logger.log(
            "\(stepName) completed in \(String(format: "%.1f", stepMs))ms (budget: \(String(format: "%.0f", budgetSeconds * 1000))ms)",
            level: .info, category: "PipelineTiming"
          )
          if changed {
            await logger.log(
              "CORRECTION_DEBUG [\(stepName)] IN:  \(inputText)",
              level: .info, category: "CorrectionDebug"
            )
            await logger.log(
              "CORRECTION_DEBUG [\(stepName)] OUT: \(outputText)",
              level: .info, category: "CorrectionDebug"
            )
          } else {
            await logger.log(
              "CORRECTION_DEBUG [\(stepName)] no change",
              level: .info, category: "CorrectionDebug"
            )
          }
        }
      } catch {
        let stepMs = (CFAbsoluteTimeGetCurrent() - stepStart) * 1000
        stepElapsedMs = stepMs
        let isTimeout = error is TimeoutError
        // #1055: AFM context-window overflow is a clean skip (dictation too long
        // for the on-device model), not a failure — raw deterministically-cleaned
        // text passes through and no "AI polish failed" is surfaced.
        let contextWindowSkip = error as? AFMContextWindowExceeded
        // #1055: an Apple Intelligence polish that TIMES OUT (the on-device model
        // stalling on a long or runaway dictation) is handled exactly like a
        // context-window skip — silent raw fallback, not an "AI polish failed"
        // error. On-device polish of long input is known-flaky and the clean
        // deterministic text is the right thing to ship. Scoped to the
        // appleIntelligence provider ONLY: cloud-provider timeouts still surface
        // (they signal a transient network issue the user should see).
        let isAppleIntelligencePolishTimeout =
          isTimeout && polishProviderAtStart == .appleIntelligence
        // #1271: an EG-1 polish timeout (the local 4B model on a very long
        // dictation) is the same class of silent skip as the AFM timeout —
        // raw deterministically-cleaned text ships, no "AI polish failed".
        // Cloud-provider timeouts still surface (transient network signal).
        // #2649 (cloud review): S1-mini is the same class. Naming only EG-1
        // here sent an S1-mini timeout down the surfaced-failure path, so a
        // slow Mac on a long dictation saw "AI polish failed" for the engine
        // that shares EG-1's server and EG-1's contract.
        let isLocalEnginePolishTimeout =
          isTimeout && (polishProviderAtStart == .egOne || polishProviderAtStart == .s1Mini)
        // #1305: the Ollama readiness preflight found local polish not usable
        // (server down / model missing) BEFORE any attempt started. This is
        // the third, SURFACED-SKIP class between Failure and Bypass: user
        // notice YES (pinned skipped-tone copy), Sentry capture NO (an
        // expected, non-crashing state the user can sit in for hours —
        // per-dictation error events would flood the tracker without signal),
        // PostHog `llm.polish_skipped` YES. Mid-flight failures on a running
        // server (post-preflight races, 5xx) keep the full surfaced-failure
        // path below. Locked by the adversarial tests in
        // TextProcessingRunnerCaptureTests.
        var localPolishSkipReason: PolishFailureReason?
        if let llmError = error as? LLMError,
          case .localPolishNotReady(let notReady) = llmError
        {
          localPolishSkipReason = notReady
        }
        // #4287 PR 3: the same local engine was writing an EnviousMeet summary. A skip with a
        // notice, like the Ollama preflight class above: no Sentry capture, no failure count.
        let summaryBusy = error as? SummaryEngineBusy
        // #4353 D3: a cloud provider with no model chosen, found before any request. The same
        // surfaced-skip class: notice yes, Sentry no, `llm.polish_skipped` once, deterministic
        // text kept, and a bypass (not failed cleanup) for the import's report.
        var cloudNoModelProvider: LLMProvider?
        if let llmError = error as? LLMError, case .cloudModelNotSelected(let provider) = llmError {
          cloudNoModelProvider = provider
          cloudSetupOutcome = .noModelChosen(provider: provider)
        } else if let provider = polishProviderAtStart, let attempted = polishModelAtStart,
          PolishFailureReason.from(error).meansCloudModelUnavailable(
            provider: provider, model: attempted)
        {
          cloudSetupOutcome = .modelUnavailable(provider: provider, model: attempted)
        }
        let reason: String
        if isAppleIntelligencePolishTimeout {
          reason =
            "skipped: on-device AI polish timed out on a long dictation, using deterministic text"
        } else if isLocalEnginePolishTimeout {
          reason =
            "skipped: EG-1 polish timed out on a long dictation, using deterministic text"
        } else if isTimeout {
          reason = "timed out"
        } else if let cw = contextWindowSkip {
          reason = "skipped: too long for on-device AI polish (\(cw.stage.rawValue))"
        } else if let notReady = localPolishSkipReason {
          reason = "skipped: Ollama polish not ready (\(notReady.telemetryTag)), using raw text"
        } else if let summaryBusy {
          reason =
            "skipped: \(summaryBusy.provider.rawValue) is writing an EnviousMeet summary, using deterministic text"
        } else if let cloudNoModelProvider {
          reason =
            "skipped: no \(cloudNoModelProvider.rawValue) model selected, using deterministic text"
        } else {
          reason = "failed: \(error.localizedDescription)"
        }
        // Apple Intelligence skips that degrade quietly to raw text instead of
        // an "AI polish failed" pill: per-request language gates (unsupported
        // input language, output-language drift) AND the PERMANENT
        // provider-incapable case (#1080 — pre-macOS-26 / Apple Intelligence
        // switched off / ineligible hardware / not compiled in).
        // `frameworkUnavailable` is thrown ONLY by AppleIntelligenceConnector
        // for those permanent states and fires on EVERY dictation for such a
        // Mac, so surfacing it nags a user who cannot fix it from the live
        // path. Log and continue with raw text; do not set `polishError`,
        // which would surface as "AI polish failed" in the UI.
        // Contract: `frameworkUnavailable` is the PERMANENT "this Mac or build
        // cannot run Apple Intelligence" state. Every TRANSIENT or actionable
        // outage MUST keep surfacing and stays OUT of this set —
        // `modelNotReady` (model downloading / org-restricted),
        // `providerUnavailable` (Ollama down), `requestFailed` (cloud 5xx),
        // `invalidAPIKey` — locked by the adversarial tests in
        // TextProcessingRunnerTests.
        // #1271: EVERY `egOneSkipped` reason joins the silent set — the
        // first-party local limb degrades quietly to deterministic text
        // (not ready / download pending / crashed / input too long), same
        // contract as the AFM family above. Locked by the adversarial
        // tests in TextProcessingRunnerTests.
        // #1448/#1461: one classification, `PolishSkipReason.init?(silentLLMError:)`,
        // read here AND by `LLMPolishStep`'s AFM catch block — replaces the prior
        // separate case-by-case switch plus a dedicated, untyped `egOneSkipReason`
        // local. `isSilentPolishSkip` is retained only as this derived boolean.
        let silentPolishSkipReason = (error as? LLMError).flatMap {
          PolishSkipReason(silentLLMError: $0)
        }
        let isSilentPolishSkip = silentPolishSkipReason != nil
        // #945: a raw `URLError.cancelled` from a torn-down request is not a real
        // failure — never surface a notice or fire a capture for it.
        // #1707 Phase 2 (Open Decision #9): a bare `CancellationError` reaching
        // here is, by construction, ALWAYS an incidental Task-tree cancellation
        // today — `RecordingFinalizer.cancel()` cannot fire once state has
        // moved past recording/loading, so no producer carries deliberate
        // user-cancel provenance. Reclassified from "abort the whole run,
        // retain the spool" to the SAME silent skip the URLError variant
        // already gets: if a limb is interrupted after valid deterministic
        // text already exists, the user gets that text, not data loss. Simply
        // deleting the old `catch is CancellationError { throw
        // CancellationError() }` line would NOT have been sufficient — an
        // unclassified `CancellationError` matches none of the OTHER silent-skip
        // conditions below and would have been treated as a SURFACED failure,
        // the opposite of the intended silent skip.
        let isCancellationLike =
          error is CancellationError
          || (error as? URLError)?.code == .cancelled

        // #2648: **the silent skips, named ONCE and read twice**, in two sets.
        //
        // These terms decide, below, whether the user is shown a failure. When
        // the bypass flag was derived from `PolishSkipReason(silentLLMError:)`
        // alone, a context-window skip was silent HERE and was reported to the
        // file-import user as failed cleanup. Two rounds of review found two
        // different members of this set; the third stopped extending the list
        // and read the expression that produces it.
        //
        // `polishBypassedSilently`: the step declined the take (a silent skip
        // reason, some of which arise after the request started; a context-window
        // skip; cancellation). File import counts these as a bypass, not a try.
        //
        // `polishTimedOutOnDevice` (#3904): an on-device polish that was asked
        // and did not answer in time. It stays silent for dictation, but it is
        // NOT a bypass, so a timed-out file-import section keeps its "Not fully
        // polished" disclosure (#2817 finding 4, founder 2026-09-12).
        //
        // `localPolishSkipReason` is deliberately NOT a member: that branch
        // SURFACES a skipped-tone notice, so the user has already been told.
        let polishBypassedSilently =
          isSilentPolishSkip || contextWindowSkip != nil || isCancellationLike
        let polishTimedOutOnDevice = isAppleIntelligencePolishTimeout || isLocalEnginePolishTimeout
        let polishSkippedSilently = polishBypassedSilently || polishTimedOutOnDevice
        if polishBypassedSilently || summaryBusy != nil || cloudNoModelProvider != nil {
          context.polishWasBypassed = true
        }
        if step.errorSurfacePolicy == .surface, let summaryBusy {
          polishNotice = summaryBusy.notice
        } else if step.errorSurfacePolicy == .surface, let cloudNoModelProvider {
          // The existing skipped-tone sentence ("no polish model is selected"); no new copy.
          polishNotice = PolishFailureReason.noModelSelected.notice(provider: cloudNoModelProvider)
        } else if step.errorSurfacePolicy == .surface, let skipReason = localPolishSkipReason {
          // #1305 surfaced skip: set the pinned skipped-tone notice, fire NO
          // Sentry capture (that is the point of the class). The composed
          // fallback covers a defensive future reason without pinned copy.
          polishNotice =
            skipReason.ollamaPreflightSkipNotice
            ?? skipReason.notice(provider: .ollama, claimsPaste: claimsPaste)
        } else if step.errorSurfacePolicy == .surface && !polishSkippedSilently {
          let model = polishModelAtStart ?? "unknown"
          if let provider = polishProviderAtStart, provider != .appleIntelligence {
            // Cloud (OpenAI/Gemini) or local (Ollama): classify the specific
            // reason once, then feed it into BOTH the self-contained on-screen
            // notice and the telemetry reason tag (#945). Both emits are
            // fire-and-forget; the raw transcript/prompt/provider-body never
            // leave the device (the reason set is closed and content-free).
            let reason = PolishFailureReason.from(error)
            // #4353 D4: a cloud model the provider says no longer exists is named, from the
            // model this take asked for (the step's entry snapshot), never current settings.
            if let attempted = polishModelAtStart,
              reason.meansCloudModelUnavailable(provider: provider, model: attempted)
            {
              polishNotice = PolishNotice(
                leadIn: .failed,
                text: CloudModelNoticeCopy.noLongerWorks(attempted, provider: provider))
            } else {
              polishNotice = reason.notice(provider: provider, claimsPaste: claimsPaste)
            }
            // #1446: EVERY attempted-and-failed polish gets a durable counted
            // record, whatever its channel. Sentry alerting is the interrupting
            // SUBSET below, not the record itself.
            recordPolishFailed(
              provider.rawValue, model, reason.telemetryTag, isTimeout, context.takeID,
              sizeForTelemetry(provider),
              provider == .openAI ? (step as? LLMPolishStep)?.openAIAuth : nil)
            // #1446: alert only where a spike could plausibly mean WE regressed.
            // A user out of credits, over quota, with no key, or with Ollama shut
            // down is not a defect: those reasons are counted, never paged. The
            // reason owns this policy (`telemetryChannel`); the runner only reads
            // it. Locked by the (reason x provider) matrix test.
            if reason.telemetryChannel(provider: provider) == .alertingSentryError {
              captureError(
                error,
                .polishProviderFailed,
                "polish",
                [
                  "provider": provider.rawValue,
                  "model": model,
                  "is_timeout": isTimeout,
                ],
                [
                  "polish.error_case": reason.telemetryTag,
                  "polish.provider": provider.rawValue,
                  "polish.is_timeout": isTimeout ? "true" : "false",
                ],
                // Split the Sentry issue per reason: `.classified` bridges every
                // reason to one NSError code, so the tag alone would merge them.
                reason.telemetryTag
              )
            }
          } else if polishProviderAtStart == .appleIntelligence {
            // Apple Intelligence: preserve today's exact wording byte-for-byte.
            // The view now renders `polishError` verbatim, so the runner owns the
            // "AI polish failed:" prefix here. AFM generation failures are
            // captured at the polish step, so no Sentry capture fires here.
            polishNotice = PolishNotice(
              leadIn: .failed, text: Self.appleIntelligenceFailureNotice(for: error))
            // #1446: the durable count MUST still cover this arm. An AFM success
            // emits `llm.polish_completed`, so omitting its failures would leave
            // `llm.polish_failed` unable to partition live polish outcomes and
            // would undercount the on-device failure rate. Only the ALERTING
            // channel is owned elsewhere (the step's `captureAFMPolishError`);
            // the count is ours. Silent AFM skips never reach here — they are
            // excluded by `isSilentPolishSkip` / `contextWindowSkip` /
            // `isAppleIntelligencePolishTimeout` above.
            recordPolishFailed(
              LLMProvider.appleIntelligence.rawValue, model,
              PolishFailureReason.from(error).telemetryTag, isTimeout, context.takeID, nil, nil)
          } else {
            // No polish-provider snapshot: a non-LLMPolishStep surfacing step
            // (only reachable in tests; production's sole `.surface` step is
            // LLMPolishStep). Preserve the legacy raw message; no capture.
            polishNotice = PolishNotice(leadIn: .failed, text: error.localizedDescription)
          }
        }
        if let polishObservedAt {
          // #3438: the same classes as above, read once more as this take's outcome; the notice
          // and the fallback text are unchanged by it.
          let result: PolishTakeResult
          if isCancellationLike {
            result = .cancelled
          } else if polishSkippedSilently {
            result = .skippedSilently
          } else if localPolishSkipReason != nil || summaryBusy != nil
            || cloudNoModelProvider != nil || polishNotice?.leadIn == .skipped
          {
            result = .skippedWithNotice
          } else {
            result = .failed
          }
          let evidence = Self.setupEvidence(
            from: error, provider: polishProviderAtStart, model: polishModelAtStart)
          settlePolishOutcome(
            result, evidence,
            observedAt: Self.observationStamp(
              evidence: evidence, result: result, step: step as? LLMPolishStep,
              fallback: polishObservedAt),
            keyReadAt: (step as? LLMPolishStep)?.setupObservation.requestStartedAt,
            observation: (step as? LLMPolishStep)?.setupObservation)
        }
        // #1055: emit a dedicated skip event so we can measure how often long
        // dictations bypass on-device polish — input the future 1-hour-recording
        // work needs. All three reasons share the `context_window_` prefix so a
        // single analytics query captures every AFM-long-dictation skip mode:
        // predicted (preflight), caught (generation overflow), timeout (stall).
        if let cw = contextWindowSkip {
          let reason: PolishSkipReason =
            cw.stage == .predicted ? .contextWindowPredicted : .contextWindowCaught
          recordPolishSkipped(
            reason.provider.rawValue, reason.telemetryTag, context.takeID,
            sizeForTelemetry(reason.provider))
        } else if isAppleIntelligencePolishTimeout {
          let reason = PolishSkipReason.contextWindowTimeout
          recordPolishSkipped(
            reason.provider.rawValue, reason.telemetryTag, context.takeID,
            sizeForTelemetry(reason.provider))
        } else if isLocalEnginePolishTimeout {
          // #1271: one `local_polish_` prefix family for every local-engine skip
          // mode. The provider is the step's entry snapshot, and the branch
          // above is only reachable when that snapshot is one of the two
          // bundled engines, so the fallback is unreachable by construction.
          let reason = PolishSkipReason.localPolishTimeout(polishProviderAtStart ?? .egOne)
          recordPolishSkipped(
            reason.provider.rawValue, reason.telemetryTag, context.takeID,
            sizeForTelemetry(reason.provider))
        } else if let silentPolishSkipReason {
          // #1448: covers all 3 AFM cases (frameworkUnavailable,
          // unsupportedInputLanguage, outputLanguageDrift) AND .egOneSkipped in
          // one branch — both tag and provider come from PolishSkipReason itself,
          // never a separately-snapshotted value.
          recordPolishSkipped(
            silentPolishSkipReason.provider.rawValue, silentPolishSkipReason.telemetryTag,
            context.takeID, sizeForTelemetry(silentPolishSkipReason.provider))
        } else if let localPolishSkipReason,
          let reason = PolishSkipReason(ollamaPreflight: localPolishSkipReason)
        {
          // #1305: preflight skips ride the same lightweight `local_polish_`
          // reason family as EG-1 — the observability split between "preflight
          // said not ready" (here) and "mid-flight failure on a running
          // server" (the capture path above) falls out of the reason strings.
          recordPolishSkipped(
            reason.provider.rawValue, reason.telemetryTag, context.takeID,
            sizeForTelemetry(reason.provider))
        } else if let summaryBusy {
          let reason = PolishSkipReason.summaryUsesEngine(summaryBusy.provider)
          recordPolishSkipped(
            reason.provider.rawValue, reason.telemetryTag, context.takeID,
            sizeForTelemetry(reason.provider))
        } else if let cloudNoModelProvider {
          let reason = PolishSkipReason.cloudNoModelSelected(cloudNoModelProvider)
          recordPolishSkipped(
            reason.provider.rawValue, reason.telemetryTag, context.takeID,
            sizeForTelemetry(reason.provider))
        }
        // #657 (2026-05-05): emit cap-trip telemetry when WordCorrectionStep
        // exceeds its 3s `maxDuration`. The step's result was discarded; raw
        // text passes through. The runner is the right owner because this is
        // where the actual discard happens.
        let logCapMessage: String
        if isTimeout, stepName == "Word Correction",
          let wcStep = step as? WordCorrectionStep
        {
          let capMs = budgetSeconds * 1000
          let inputChars = input.text.count
          TelemetryService.shared.customWordsTimeoutFired(
            vocabSize: wcStep.correctorVocabulary.terms.count,
            elapsedMs: stepMs,
            inputChars: inputChars
          )
          logCapMessage =
            "\(stepName) timed out at \(String(format: "%.0f", capMs))ms cap after \(String(format: "%.1f", stepMs))ms — skipping"
        } else {
          logCapMessage =
            "\(stepName) \(reason) after \(String(format: "%.1f", stepMs))ms — skipping"
        }
        Task {
          await logger.log(logCapMessage, level: .info, category: "TextProcessing")
        }
        // Heart & Limbs: limb failed, continue with input text
      }
      // #5005: on success, throw and timeout alike, an Ollama take asked to translate only if
      // its model was sent the translate prompt. A local model, or a timeout before the step
      // decided, is not a translation, so finalization must not call it a failed one.
      if polishProviderAtStart == .ollama {
        context.requestedTranslationTarget = ollamaAdmission.target
      }
      let timingLine = Self.stepTimingLine(
        name: stepName, milliseconds: stepElapsedMs, ran: true)
      Task { await logger.log(timingLine, level: .info, category: "Pipeline") }
    }
    return TextProcessingRunResult(
      context: context, polishNotice: polishNotice, polishTakeOutcome: polishTakeOutcome,
      cloudSetupOutcome: cloudSetupOutcome)
  }

  /// #3438: where the step observed what `evidence` (or a polished `result`) says, from the
  /// step's own stamps; `fallback` (the step's start) when it recorded none.
  static func observationStamp(
    evidence: PolishSetupEvidence?, result: PolishTakeResult, step: LLMPolishStep?,
    fallback: ContinuousClock.Instant
  ) -> ContinuousClock.Instant {
    let seen = step?.setupObservation
    let stamp: ContinuousClock.Instant?
    switch evidence {
    case .cloudKeyMissing?, .cloudKeyUnreadable?:
      // The connector reads the saved key first thing in the request.
      stamp = seen?.requestStartedAt
    case .cloudKeyRejected?, .cloudKeyRejectedClassified?:
      stamp = seen?.requestEndedAt
    case .ollamaUnreachable?, .ollamaModelUnavailable?, .ollamaNoModel?:
      stamp = seen?.probeAnsweredAt
    case .cloudNoModel?:
      // No request was made; the entry gate is where it was seen.
      stamp = seen?.cloudModelCheckedAt
    case .cloudModelUnavailable?:
      stamp = seen?.requestEndedAt
    case .localEngineNotReady?, .localEngineDownloadPending?:
      stamp = seen?.requestEndedAt
    case .appleUnavailable?, .appleModelNotReady?:
      // #1454: the Apple path stamps `requestEndedAt` around its polish call.
      stamp = seen?.requestEndedAt
    case nil:
      stamp = result == .polished ? seen?.requestEndedAt : nil
    }
    return stamp ?? fallback
  }

  /// #3438: what a polish error says about the setup, from its TYPE only (never a message).
  /// Nil for every error that is not about setup: timeouts, length limits, server errors,
  /// crashes, output rejection. Apple Intelligence's `frameworkUnavailable` and `modelNotReady` are
  /// evidence only for the Apple provider (#1454); for any other provider they are nil.
  ///
  /// `provider` and `model` are the step's entry snapshot. They are read for ONE question, through
  /// the shared `meansCloudModelUnavailable`: whether a cloud request's failure means the chosen
  /// model cannot be used (a 404, or a leftover audio-input model's 400). A 403 (`.accessDenied`)
  /// is not counted: at request time it can be about the whole key or project, not this model.
  static func setupEvidence(
    from error: any Error, provider: LLMProvider?, model: String?
  ) -> PolishSetupEvidence? {
    guard let llmError = error as? LLMError else { return nil }
    if case .classified(let reason) = llmError, let provider, let model,
      reason.meansCloudModelUnavailable(provider: provider, model: model)
    {
      return .cloudModelUnavailable
    }
    switch llmError {
    case .cloudModelNotSelected: return .cloudNoModel
    case .classified(.apiKeyMissing), .classified(.chatGPTSignInNeeded): return .cloudKeyMissing
    case .classified(.apiKeyUnreadable), .classified(.chatGPTSessionUnreadable):
      return .cloudKeyUnreadable
    case .invalidAPIKey: return .cloudKeyRejected
    case .classified(.apiKeyRejected), .classified(.chatGPTSignedOut):
      return .cloudKeyRejectedClassified
    case .localEngineSkipped(.notReady, _), .egOneSkipped(.notReady): return .localEngineNotReady
    case .localEngineSkipped(.downloadPending, _), .egOneSkipped(.downloadPending):
      return .localEngineDownloadPending
    case .localPolishNotReady(.providerUnreachable): return .ollamaUnreachable
    case .localPolishNotReady(.modelUnavailable): return .ollamaModelUnavailable
    case .localPolishNotReady(.noModelSelected): return .ollamaNoModel
    case .frameworkUnavailable where provider == .appleIntelligence: return .appleUnavailable
    case .modelNotReady where provider == .appleIntelligence: return .appleModelNotReady
    default: return nil
    }
  }

  /// #3142: the Apple Intelligence failure notice, one localized frame around the error's own
  /// sentence. The detail is the error's translated display message when it has one; other
  /// errors keep their existing description. The log's `reason` is built separately from
  /// `localizedDescription` and is unchanged by this.
  nonisolated static func appleIntelligenceFailureNotice(for error: any Error) -> String {
    let detail = (error as? LLMError)?.localizedDisplayMessage ?? error.localizedDescription
    return String(
      localized: "AI polish failed: \(detail)",
      comment:
        "Dictation notice: Apple Intelligence polish failed. %@ is the reason, one sentence, already translated or from the system."
    )
  }
}

/// #5005: one runner dispatch's record of the translation target its Ollama polish admitted.
@MainActor
private final class TranslationAdmissionSlot {
  var target: DictationTranslationTarget?
}
