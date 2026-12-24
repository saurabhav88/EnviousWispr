import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprServices
import Foundation

/// Polishes transcribed text using an LLM provider.
///
/// Phase 0 (#640) — receives the polish lane (built-in + user terms only;
/// pack terms NEVER reach this step). Adopts `PolishVocabularyConsumer`
/// instead of the prior `CustomWordsConsumer`. Bible §2.2.
@MainActor
public final class LLMPolishStep: TextProcessingStep, PolishVocabularyConsumer {
  public let name = "LLM Polish"

  /// LLM polish failures are user-visible: surface them to `polishError` so
  /// the runner shows the "AI polish failed" banner. All other steps inherit
  /// the default `.swallow` from the protocol extension.
  internal var errorSurfacePolicy: ErrorSurfacePolicy { .surface }

  /// The polish provider of this piece of work. Set only through `setPolish(provider:model:)`,
  /// with the model, so the two can never disagree.
  public private(set) var llmProvider: LLMProvider = .none
  /// #4473: the exact polish model of this piece of work. For EG-1 it names one size, and only
  /// that size's runtime may answer. nil means the work names an EG-1 size this build does not
  /// know: local polish is skipped and the deterministic text is delivered; no other size is
  /// used.
  public private(set) var polishModelID: LocalPolishModelID? = .singleModel(for: .none)

  /// The ONE way to say what polishes this piece of work: the provider and the exact model,
  /// together, from the work's frozen settings (a dictation's session configuration, a
  /// recovery or import snapshot). There is no provider-only form: a provider alone does not
  /// say which EG-1 size, and guessing one is how a take gets another size's weights.
  public func setPolish(provider: LLMProvider, model: LocalPolishModelID?) {
    precondition(
      model == nil || model?.provider == provider, "the polish model is not the provider's")
    llmProvider = provider
    polishModelID = model
  }
  /// #4353 D2: no model until the session's settings set one; never a preselected default.
  public var llmModel: String = ""
  /// #4353 D6: the cloud model list the operation captured, set beside `llmProvider` and
  /// `llmModel` at the same three points (dictation start, the import freeze, recovery replay)
  /// and snapshotted at `process` entry with them. Nil means no list: every id is unlisted.
  public var cloudModelList: CloudModelList?
  /// #5393 Faster polish: whether this take asks OpenAI or Claude for the fast lane. Set at
  /// dictation start from the frozen session config (false for an Escape-recovered take);
  /// file import and recovery replay leave it false. Snapshotted at `process` entry. The
  /// listed row's `fastMode` still decides; a model without it never asks.
  public var fasterPolish = false
  /// #5394: which OpenAI credential this take uses. Set beside `cloudModelList` at the same three
  /// points, frozen for the take.
  public var openAIAuth: OpenAIAuthMode = .apiKey
  public var polishInstructions: PolishInstructions = .default
  /// #2649: the user's S1-mini control-line picks. Frozen per recording like
  /// provider and model (`DictationSessionConfig`), replayed from the spool on
  /// recovery, and read by exactly one builder. Every other provider ignores it.
  public var s1Control: S1ControlSettings = .default
  public var polishVocabulary: PolishVocabulary = .empty

  struct FileBatchMember {
    let context: TextProcessingContext
    fileprivate let provider: LLMProvider
    fileprivate let model: String
    fileprivate let config: LLMProviderConfig
    fileprivate let system: String?
    fileprivate let mode: PolishMode
    fileprivate let vocabulary: PolishVocabulary
    fileprivate let backend: ASRBackendType?
  }

  private struct FileBatchInput {
    let id: UUID
    let members: [FileBatchMember]
    let text: String
  }
  private var fileBatchInput: FileBatchInput?
  private var fileBatchOutput: (id: UUID, contexts: [TextProcessingContext])?
  private var fileBatchConsumed = false

  /// Inspection does not dispatch or emit bypass events. The existing prompt predicate
  /// excludes short/minimal-edit inputs; their ordinary path owns any bypass notice.
  func fileBatchMember(_ context: TextProcessingContext) -> FileBatchMember? {
    // #2905 prepared-input checks found a lost speaker-leading word in GPT-4o mini
    // batches and a changed source noun in Haiku 4.5, retained by matched ordinary
    // requests. Keep these families, including dated aliases, on individual calls:
    // valid section tags alone cannot establish that cleanup preserved meaning.
    // The rule and its reasons live in `LLMProvider.allowsFileBatch(model:list:)`: a listed
    // row's `allowsFileBatch`, else the compiled prefix fallback (#2905).
    guard [.openAI, .gemini, .claude].contains(llmProvider),
      llmProvider.allowsFileBatch(model: llmModel, list: cloudModelList),
      DefaultPromptPlanner.cloudRequiresMinimalEdits(context.text) == false,
      context.polishedText == nil, context.fileBatchCompletionID == nil,
      context.polishWasBypassed == false
    else { return nil }
    let plan = promptPlan(
      context: context, provider: llmProvider, model: llmModel, ollamaRemote: nil,
      s1Control: s1Control, vocabularySnapshot: PromptVocabulary.fromLegacy(polishVocabulary.terms),
      namedLanguage: nil, translationTarget: nil)
    guard plan.family == .cloudFixed, plan.envelope.messages.count == 2,
      let pair = plan.envelope.asSingleTurn()
    else { return nil }
    return FileBatchMember(
      context: context, provider: llmProvider, model: llmModel,
      config: providerConfig(
        context: context, provider: llmProvider, model: llmModel,
        cloudModelList: cloudModelList, ollamaThinks: nil),
      system: pair.system, mode: plan.mode, vocabulary: polishVocabulary, backend: backend)
  }

  private static func sameConfig(_ lhs: LLMProviderConfig, _ rhs: LLMProviderConfig) -> Bool {
    lhs.model == rhs.model && lhs.apiKeyKeychainId == rhs.apiKeyKeychainId
      && lhs.outputTokens == rhs.outputTokens && lhs.temperature == rhs.temperature
      && lhs.thinking == rhs.thinking && lhs.detectedLanguage == rhs.detectedLanguage
      && lhs.fastAttempt == rhs.fastAttempt && lhs.openAIAuth == rhs.openAIAuth
  }

  /// Pure compatibility query for incremental packing; prepare uses the same decision.
  func canShareFileBatch(_ members: [FileBatchMember]) -> Bool {
    guard members.count > 1,
      let first = members.first, let own = fileBatchMember(first.context),
      own.provider == first.provider, own.model == first.model,
      own.system == first.system, Self.sameConfig(own.config, first.config),
      own.vocabulary == first.vocabulary, own.backend == first.backend,
      members.allSatisfy({ member in
        member.provider == first.provider && member.model == first.model
          && Self.sameConfig(member.config, first.config) && member.system == first.system
          && member.vocabulary == first.vocabulary && member.backend == first.backend
          && member.context.language == first.context.language
          && member.context.languageSource == first.context.languageSource
      })
    else { return false }
    return true
  }

  /// A fresh group step accepts only members with identical existing instruction/config policy.
  /// nil asks the caller to use ordinary processing, with no cloud request made here.
  func prepareFileBatch(_ members: [FileBatchMember]) -> TextProcessingContext? {
    guard fileBatchConsumed == false, fileBatchInput == nil, fileBatchOutput == nil,
      canShareFileBatch(members), let first = members.first
    else { return nil }
    let text = SectionEnvelope.wrap(members.map { $0.context.text })
    let batch = FileBatchInput(id: UUID(), members: members, text: text)
    fileBatchInput = batch
    var context = first.context
    context.text = text
    context.polishedText = nil
    context.fileBatchCompletionID = nil
    return context
  }

  /// Consume once, and only when the shared timed runner accepted this invocation's receipt.
  func takeFileBatchResults(accepted context: TextProcessingContext) -> [TextProcessingContext]? {
    defer {
      fileBatchConsumed = true
      fileBatchInput = nil
      fileBatchOutput = nil
    }
    guard fileBatchConsumed == false, let input = fileBatchInput, let output = fileBatchOutput,
      context.fileBatchCompletionID == input.id, output.id == input.id
    else { return nil }
    return output.contexts
  }

  // MARK: - Multilingual v1 (W3)

  /// Language detection outcome from the autodetect stack. Set by
  /// `WhisperKitPipeline` after the detector runs, before finalization.
  /// Nil for the Parakeet highway or pre-W2 callsites. The planner falls
  /// back to legacy (locked-equivalent) behavior when nil.
  public var languageDetection: LanguageDetectionResult?

  /// Active ASR backend for this polish step. Set at init time by the
  /// owning pipeline (Parakeet or Whisper) so the prompt planner can
  /// dispatch on explicit engine identity rather than inferring it from
  /// the absence of `languageDetection`. Nil for standalone callsites
  /// (e.g. crash-recovery's `RecoveryTextProcessor`, #1063) that do not know
  /// the original ASR engine; the planner preserves legacy passthrough then.
  public var backend: ASRBackendType?

  /// Injectable prompt planner. DefaultPromptPlanner in production, mockable in tests.
  public var promptPlanner: any PromptPlanning = DefaultPromptPlanner()

  /// Injectable polisher factory (#827 PR-8). Default reproduces the per-provider
  /// connector switch; returns nil for `.none` so the call site owns the
  /// breadcrumb plus throw. Tests inject a controllable polisher to exercise the
  /// post-await settings snapshot. Mirrors `promptPlanner` above; `internal`
  /// because only the same-module factory and `@testable` tests reach it.
  /// #4353 D6: the fourth argument is the cloud model list `process` captured at entry; the
  /// cloud connectors are built per operation around it.
  typealias PolisherFactory = @MainActor (
    LLMProvider, KeychainManager, OutputClassifierProtocol?, CloudModelList?
  ) -> (any TranscriptPolisher)?
  var makePolisher: PolisherFactory = { provider, keychain, classifier, cloudModelList in
    switch provider {
    case .openAI: OpenAIConnector(keychainManager: keychain, cloudModelList: cloudModelList)
    case .gemini: GeminiConnector(keychainManager: keychain)
    case .claude: ClaudeConnector(keychainManager: keychain, cloudModelList: cloudModelList)
    // #2641: Ollama has no keychain; the retry telemetry seam rides in explicitly.
    case .ollama: OllamaConnector(telemetrySink: keychain.telemetrySink)
    // #832/#913 PR8: the on-device output-safety classifier runs ONLY on Apple
    // Intelligence output (the path where AFM can compose artifacts). Injected
    // via init — fail-open when nil (not yet prewarmed / load failed).
    case .appleIntelligence: AppleIntelligenceConnector(classifier: classifier)
    // #1271: the EG-1 connector needs the live server endpoint, which this
    // three-argument seam does not carry. `process()` routes `.egOne`
    // through `makeEGOnePolisher` + `egOneRuntime` BEFORE consulting this
    // factory; reaching this case means no runtime handle was injected —
    // return nil and let the call site's `.egOne` branch throw the silent
    // bypass (never the surfaced `providerUnavailable`).
    case .egOne: nil
    // #2649: same shape as EG-1 above and for the same reason — the S1-mini
    // connector needs the live server endpoint, which this seam does not carry.
    // Chunk 3 routes `.s1Mini` through the coordinator before consulting this
    // factory; reaching this case means no runtime handle was injected.
    case .s1Mini: nil
    case .egM: nil
    case .none: nil
    }
  }

  /// EG-1 runtime handle (#1271), injected by the composition root through
  /// `KernelDictationDriverFactory` / `RecoveryTextProcessor` — same
  /// threading as `keychainManager`. Nil (standalone callsites, tests, or
  /// pre-wiring) means every `.egOne` polish silently skips.
  /// Bytes the context preflight reserves for everything that is NOT the
  /// transcript: the system prompt and the chat framing around it.
  ///
  /// `package` so `LocalPolishPromptOverheadTests` binds THIS value rather than
  /// restating it. A test that restates a constant passes when production
  /// changes, which is how the previous 256 survived beside EG-1's 1,147-byte
  /// system prompt with nothing failing.
  /// `nonisolated` so a test can bind to it without a main-actor hop. It is a
  /// constant, so isolation buys nothing and only makes the value harder to
  /// check from where checking matters.
  package nonisolated static let localPromptOverheadBytes = 1536

  /// The longest ASCII transcript the context preflight below admits for a
  /// local engine with this window, in characters. ONE formula, read by the
  /// settings copy that promises a dictation length, so the promise cannot
  /// outrun the guard (#2649 cloud review P2: the S1-mini explainer claimed
  /// 12 minutes against a guard that skips anything over about 4).
  ///
  /// Derived from the preflight's own terms, worst case on both sides: input
  /// counted in bytes (ASCII: one per character), output budget equal to the
  /// input length, plus the prompt overhead. For ASCII that solves to
  /// `(window - overhead) / 2`. Non-ASCII text admits fewer characters, which
  /// is the safe direction for a promise.
  public nonisolated static func localPolishTranscriptCeiling(contextTokens: Int) -> Int {
    max(0, (contextTokens - localPromptOverheadBytes) / 2)
  }

  /// True when `text` cannot fit a local engine's window, so its cleanup is skipped whole. The
  /// chain also asks it before loading a model the take would not use (#5537).
  nonisolated static func exceedsLocalWindow(_ text: String, contextTokens: Int) -> Bool {
    text.utf8.count + max(text.count, LLMConstants.ollamaMaxTokens) + localPromptOverheadBytes
      > contextTokens
  }

  /// #4473: the bundled-server runtime handles, by exact model. A model with no handle here is
  /// not served: its take is skipped as "not ready", never answered by another model's handle.
  public var localRuntimes: [LocalPolishModelID: any EGOneEndpointProviding] = [:]

  /// EG-1 at its full size.
  public var egOneRuntime: (any EGOneEndpointProviding)? {
    get { localRuntimes[.egOne(.full)] }
    set { localRuntimes[.egOne(.full)] = newValue }
  }

  /// S1-mini runtime handle (#2649). SEPARATE from EG-1's, deliberately: both
  /// resolve an endpoint from the same coordinator, and that coordinator returns
  /// nil for a model that is not the resident one. Sharing one handle would
  /// throw that answer away and let a polish be served by other weights.
  public var s1MiniRuntime: (any EGOneEndpointProviding)? {
    get { localRuntimes[.singleModel(for: .s1Mini)] }
    set { localRuntimes[.singleModel(for: .s1Mini)] = newValue }
  }

  /// Test seam for `.egOne` (mirrors `makePolisher` for the other
  /// providers): production builds the localhost connector from the live
  /// endpoint; tests substitute a spy without a real server.
  /// #4473: the production connector is supplied through `localPolishers` at construction;
  /// this step names no engine and has no connector of its own to fall back to.
  var makeEGOnePolisher: @MainActor (LocalPolishEndpoint) -> any TranscriptPolisher

  /// #3111 test seam: the English-stretch scan EG-1 language naming runs on the text it is
  /// about to send. Production reads the real recogniser.
  var englishStretchScanner: @Sendable (String) -> DictationLanguageResolver.EnglishStretchScan =
    DictationLanguageResolver.englishStretch

  /// #2649 test seam, mirroring `makeEGOnePolisher`. A separate factory rather
  /// than one that switches on provider: the two connectors differ in what an
  /// empty answer MEANS, and a single factory would put that decision in the
  /// pipeline instead of in the connector that owns it.
  /// #4473: supplied through `localPolishers` at construction, like EG-1's.
  var makeS1MiniPolisher: @MainActor (LocalPolishEndpoint) -> any TranscriptPolisher

  /// #1305 test seam (mirrors `makeEGOnePolisher`): the Ollama readiness
  /// preflight consulted by the `.ollama` entry gate in `process()`.
  /// Production probes the real connector (one GET /api/tags on the same base
  /// URL polish would use, ~1s hard ceiling); tests inject a fixed answer so
  /// the gate is exercised without a live server.
  var ollamaReadinessProbe: @MainActor (String) async -> OllamaReadiness = { model in
    await OllamaConnector().preflightReadiness(model: model)
  }

  /// Holds the app-owned output-safety classifier (#832/#913 PR8). Read LAZILY
  /// at polish time (not at build time) so the value set after async prewarm is
  /// picked up by the next polish. Nil for standalone callsites without one.
  public var outputClassifierHolder: OutputClassifierHolder?

  /// Called before LLM processing starts (pipeline uses this to set .polishing state).
  public var onWillProcess: (() -> Void)?

  /// Called when the text is handed to the connector: after every check here that can skip the polish, so
  /// not for a short text or an engine that is not ready. `text` of the context is what the model gets.
  /// The polish does not wait for what this starts.
  var onRequest: ((TextProcessingContext) -> Void)?

  /// #4287 PR 3: the provider of the EnviousMeet summary call running on a local engine now, or
  /// nil. Only the live dictation steps are wired (`WisprBootstrapper`); file import, re-polish
  /// and recovery keep this default and never skip for a summary.
  public var runningLocalSummary: @MainActor () -> LLMProvider? = { nil }

  /// Streaming token callback — invoked with each text fragment as it arrives from the LLM.
  public var onToken: (@Sendable (String) -> Void)?

  private let keychainManager: KeychainManager
  private let telemetry: TelemetrySeams

  /// Every telemetry signal this step owns, as ONE value (#1461) — mirrors
  /// `TextProcessingRunner.TelemetrySeams` exactly (struct-of-closures,
  /// `.live`/`.silent` static presets, memberwise init), deliberately kept as
  /// a SEPARATE type: the two gate different call sites and different
  /// failure domains, so merging them would couple unrelated owners.
  ///
  /// Before this type, `RecoveryTextProcessor` could silence the runner's own
  /// three seams via `TextProcessingRunner.TelemetrySeams.silent` but had no
  /// way to reach this step's own emitters (5 pre-existing, plus the too-short
  /// skip event this plan adds) — they fired identically on a live take and a
  /// recovered replay. This seam closes that gap.
  struct TelemetrySeams {
    let limbFailureObserved: @MainActor (String, String, String, String, Int?) -> Void
    let breadcrumbStarted: @MainActor (String, [String: Any]?) -> Void
    let captureProviderInitError: @MainActor (any Error & StableSentryErrorIdentity) -> Void
    let captureAFMPolishError: @MainActor (any Error) -> Void
    let breadcrumbCompleted: @MainActor (String, [String: Any]?) -> Void
    /// The too-short bypass's own emit — this path returns from `process()`
    /// before `TextProcessingRunner` ever sees it, so the step must own this
    /// emission itself (#1448). Every OTHER skip reason (the AFM trio,
    /// EG-1, context-window, Ollama preflight) remains the runner's
    /// responsibility, routed through its own, separate `recordPolishSkipped`
    /// seam — this field does not duplicate that.
    /// `takeID` (#1846) is the LIVE in-flight take — polish runs before the session
    /// terminal, so the concluded key is not yet stamped.
    /// The last parameter (#4473) is the frozen EG-1 size, nil for every other provider.
    let recordPolishSkipped: @MainActor (String, String, String?, String?) -> Void
    /// #3111: which instruction EG-1's named-language prompt selected, for the take's
    /// terminal row. `(takeID, hint)`. Silenced for recovery and file import like the rest.
    let recordPolishLanguageHint: @MainActor (String, String) -> Void

    static let live = TelemetrySeams(
      limbFailureObserved: { limb, op, result, cat, dur in
        TelemetryService.shared.limbFailureObserved(
          limb: limb, operation: op, result: result, errorCategory: cat, durationMs: dur)
      },
      breadcrumbStarted: { message, data in
        SentryBreadcrumb.add(stage: "polish", message: message, data: data)
      },
      captureProviderInitError: { error in
        SentryBreadcrumb.captureError(error, category: .providerInitFailed, stage: "polish")
      },
      captureAFMPolishError: { error in
        SentryBreadcrumb.captureAFMPolishError(error)
      },
      breadcrumbCompleted: { message, data in
        SentryBreadcrumb.add(stage: "polish", message: message, data: data)
      },
      recordPolishSkipped: { provider, reason, takeID, modelSize in
        TelemetryService.shared.polishSkipped(
          provider: provider, reason: reason, takeID: takeID, modelSize: modelSize)
      },
      recordPolishLanguageHint: { takeID, hint in
        TelemetryService.shared.recordPolishLanguageHint(takeID: takeID, hint: hint)
      })

    /// Returns a seam that discards every signal unconditionally — `seams` is
    /// intentionally unused by the discarding closures, so the guarantee does
    /// not depend on what's wrapped. Defaulted to `.live` so production call
    /// sites keep the old `.silent` shape (`telemetry: .silent()`); this is
    /// the ONLY definition of "silent" (#1593) — there is no separate hardcoded
    /// no-op constant a future edit could let drift out of sync with it, and
    /// a test can inject a spy-backed seam here and assert the spy recorded
    /// zero calls, proving the discard mechanism itself rather than only
    /// reading the closure bodies below by eye.
    static func silent(wrapping seams: TelemetrySeams = .live) -> TelemetrySeams {
      TelemetrySeams(
        limbFailureObserved: { _, _, _, _, _ in },
        breadcrumbStarted: { _, _ in },
        captureProviderInitError: { _ in },
        captureAFMPolishError: { _ in },
        breadcrumbCompleted: { _, _ in },
        recordPolishSkipped: { _, _, _, _ in },
        recordPolishLanguageHint: { _, _ in })
    }
  }

  public var isEnabled: Bool {
    llmProvider != .none
  }

  /// The bundled engine a take is about to ask, which the chain brings up before asking
  /// (#5537). Nil for every other provider, for a model no runtime serves, and while an
  /// EnviousMeet summary holds the engine: that take is skipped with a notice and no request.
  var takeModelRuntime: (any EGOneLeaseProviding)? {
    guard llmProvider == .egOne || llmProvider == .s1Mini,
      SummaryEngineClash.busyEngine(
        dictation: llmProvider, dictationOllamaRemote: nil,
        runningLocalSummary: runningLocalSummary()) == nil,
      let model = polishModelID
    else { return nil }
    return localRuntimes[model] as? any EGOneLeaseProviding
  }

  /// Provider-aware timeout budget for providers whose cost does not scale here.
  /// (#1770 corrected an older claim on this line that "cloud providers respond
  /// in <2s so 5s is generous": false for Gemini on the measured long
  /// dictations (11,324 chars took 6.12s, 66,896 took 50.65s), and #158 already
  /// measured a 9.16s Claude call. Gemini and, since #2093, OpenAI scale via
  /// `maxDuration(for:)` below; the rest keep fixed budgets. #2093 closes the
  /// OpenAI half of #1833; the Claude half stays open by choice, since #158
  /// measured that provider directly.)
  /// Local models (Ollama 12B) generate ~18 tok/s and need 10-15s for long dictations.
  /// Apple Intelligence runs on-device with variable latency depending on model size.
  public var maxDuration: Duration {
    switch llmProvider {
    case .ollama: return .seconds(15)
    // #1271: EG-1 runs the same class of local generation as Ollama (a 4B
    // model at local token rates on long dictations) — same 15 s budget,
    // precedent-cited from the `.ollama` line above. A timeout is a SILENT
    // skip for this provider (TextProcessingRunner), never a surfaced error.
    case .egOne: return .seconds(15)
    // #2649: S1-mini is a 0.6B model, far smaller than EG-1's 4B, so this
    // budget is generous rather than tight. It is deliberately the SAME number
    // and not a tuned smaller one: a separate constant would be a second thing
    // to keep in step for no measured benefit, and the §3.7 length guard —
    // not the clock — is what bounds this provider's worst case.
    case .s1Mini: return .seconds(15)
    case .egM: return .seconds(15)
    case .appleIntelligence: return .seconds(Self.appleBudgetSeconds)
    // #158 pre-merge latency receipt (30 real calls, Haiku + Sonnet 4.6,
    // short/medium/long): observed max 7.47s (Sonnet, long bucket), with
    // two Haiku calls over 4.6s. The shared backstop below was 5 s when this
    // receipt was written and would have truncated that real tail; #2093 raised
    // the openAI/gemini arm to this same 15 s, so the contrast is now with the
    // 10 s that the paragraph below rejects, not with 5 s. The picker offers every live-discovered
    // model, including several Opus tiers the bucketed receipt never
    // measured — the separate all-models sweep recorded a real successful
    // claude-opus-4-5-20251101 call at 9.16s (Codex r10), which would leave
    // almost no margin under a 10s deadline before TextProcessingRunner
    // cancels a valid in-flight polish and silently falls back to raw text.
    // 15s matches Ollama/EG-1's existing local-generation precedent above
    // rather than inventing a new number, with real headroom over the
    // worst real value measured across every offered model so far.
    case .claude: return .seconds(15)
    // #2093: raised from 5 s. The 5 s base was never measured against the live
    // distribution — it was the original backstop, and #1770 fixed only the LONG
    // tail above it. Production, 30 days, SUCCESSFUL Gemini polishes: 263 under
    // 1 s, 197 at 1-2 s, 41 at 2-3 s, 23 at 3-4 s, 9 at 4-5 s. The distribution
    // thins and never stops, so a 5 s cut sits INSIDE it and took 54 polishes
    // from 7 users in that window (`ENVIOUSWISPR-32`). 15 s is not a new number:
    // it is the `.claude` value directly above, whose own receipt records a real
    // 9.16 s call, and it clears every successful cloud polish we have ever
    // recorded (max 5.3 s) by ~3x.
    //
    // This budget IS a real bound — measured, not assumed. `withThrowingTimeout`
    // returns the caller at the budget on every shape we ship, including Gemini's
    // SSE `bytes(for:)` stream and this runner's `@MainActor` executor bridge
    // (four-arm probe against stalling localhost servers, 2026-09-03). An earlier
    // draft of #2093 claimed the opposite and was wrong.
    case .openAI, .gemini: return .seconds(15)
    // No provider selected: polish never runs, so this value is unreachable in
    // practice. Left at 5 s deliberately rather than swept along with the two
    // above, which would imply a measurement that does not exist for it.
    case .none: return .seconds(5)
    }
  }

  /// Gemini (#1770) and OpenAI (#2093) scale their budget with the transcript;
  /// every other provider keeps a fixed one.
  ///
  /// A fixed 5 s was timing out long dictations. Measured live against
  /// real dictations, Gemini in fast mode: 1,709 chars -> 1.33 s, 4,605 -> 2.69 s,
  /// 11,324 (a 10-minute dictation) -> 6.12 s, 66,896 (the longest transcript we
  /// have recorded) -> 50.65 s. The last measurement under the old 5 s budget was
  /// 4,605 chars at 2.69 s, so the crossing lies between 4,605 and 11,324 chars;
  /// the measured long cases lost their polish and showed the failure notice. Production corroborates it: Gemini's
  /// `llm_seconds` maxes at 5.05 s against the 5 s cap — a censored distribution.
  ///
  /// A larger FIXED number is not the fix. It would make a 20-word dictation
  /// wait far longer than today before its raw text appears, degrading the
  /// common case (p50 is 8 seconds of speech) to rescue the 0.1% tail.
  ///
  /// So: `base + inputChars / 500`. Throughput measured 1,285 / 1,712 / 1,850 /
  /// 1,320 chars per second across those four long buckets, so budgeting 500
  /// chars/second leaves ~2.6x margin on the variable part alone. Headroom
  /// lands at 6x / 6x / 4.5x / 2.7x across the table above.
  ///
  /// `base` was 5 s, chosen to preserve the then-current short-dictation failure
  /// speed (110 chars -> 5.22 s). **#2093 raised it to 15 s**: preserving that
  /// speed was preserving the defect, because the failures are concentrated on
  /// SHORT dictations — measured median 106 chars, 26 of 54 under 100 — so the
  /// base, not the per-character term, is what was cutting them off.
  ///
  /// #1831 removed the 60 s deep base along with the Deep-reasoning toggle that
  /// was its only trigger. The measurement that justified it is kept because it
  /// is evidence, not dead code: deep mode spent a measured 42.2-42.4 s
  /// thinking BEFORE the first byte, a fixed cost rather than a per-character
  /// one. No caller can request that shape any more — the capability table now
  /// holds one value per model, each of them the toggle's OFF value — so there
  /// is ONE base for every Gemini request in the shipped default configuration.
  /// That base was 5 s when #1831 wrote this and is 15 s since #2093; the point
  /// the paragraph makes is that there is only one of it, not what it equals.
  ///
  /// Capped at `LLMNetworkSession.resourceTimeoutSeconds`, which this file now
  /// READS rather than restating (#2635): beyond that the transport terminates
  /// the attempt anyway, so a larger logical budget buys another long attempt
  /// rather than preserving the first response.
  ///
  /// Transport liveness is NOT reimplemented here — the shared session already
  /// provides the inter-data idle timer (`requestTimeoutSeconds`) and the
  /// whole-transfer cap (`resourceTimeoutSeconds`). Both numbers live there and
  /// nowhere else, so this paragraph cannot go stale by them changing.
  /// Reads `llmProvider` live, exactly as the existing `maxDuration` above
  /// already does at this same call site. Safe because `PipelineSettingsSync`
  /// deliberately does NOT mirror it onto a live step — `.llmProvider` ("live
  /// steps are seeded per recording, so nothing to mirror here") is an explicit
  /// no-op there, and the value is frozen into `DictationSessionConfig` at
  /// record start. The only writers are session start and
  /// `RecoveryTextProcessor.applySettings`, neither of which runs while a
  /// `process()` is in flight.
  ///
  /// The KNOWN LIMIT this carried — that a mirrored settings change could let
  /// the budget and the request disagree, giving a deep request the 5 s fast
  /// budget — was retired by #1831 along with the toggle. There is now one base
  /// for every Gemini request, so a torn read cannot produce a budget/request
  /// mismatch on this axis. `llmProvider` and `llmModel` retain the invariant
  /// above.
  /// #2093: OpenAI joins Gemini on the scaled form. It was on a FIXED 5 s while
  /// Gemini scaled, which is the gap #1833 tracks — a long OpenAI dictation had
  /// the same truncation #1770 fixed for Gemini, with no receipt saying 5 s was
  /// right for it. Claude keeps its fixed 15 s: #158's receipt measured that
  /// provider directly, and widening it here would be a change nothing measured.
  public func maxDuration(for context: TextProcessingContext) -> Duration {
    guard llmProvider == .gemini || llmProvider == .openAI else { return maxDuration }
    let scaled =
      Self.cloudBaseSeconds + Double(context.text.count) / Self.cloudCharsPerSecond
    return .seconds(min(Self.cloudMaxBudgetSeconds, scaled))
  }

  /// Apple Intelligence's polish budget. The step also enforces it itself (#5026), because on
  /// macOS 26 a cancelled call keeps running and the runner's task-group timeout waits for it.
  private static let appleBudgetSeconds: Double = 10

  /// Test seam: a shorter Apple deadline. Never read from settings, environment or launch
  /// arguments; production always uses `appleBudgetSeconds`, and using it is logged.
  package var appleDeadlineSecondsForTesting: Double?

  /// #2093: 5 -> 15. Rationale and the production distribution behind it live at
  /// the `.openAI, .gemini` arm of `maxDuration` above; not restated here so the
  /// two cannot drift apart.
  private static let cloudBaseSeconds: Double = 15
  /// Budgeted throughput, ~2.6x slower than the slowest measured rate (#1770).
  private static let cloudCharsPerSecond: Double = 500
  /// #2635: READS the transport ceiling rather than restating it. It used to be
  /// a literal `180` with a comment claiming it matched
  /// `URLSession.timeoutIntervalForResource` — a claim nothing enforced, so the
  /// two could drift apart with the comment still asserting they had not.
  /// Beyond this the transport kills the attempt regardless, so a larger logical
  /// budget buys another attempt rather than preserving the first response.
  private static let cloudMaxBudgetSeconds: Double =
    LLMNetworkSession.resourceTimeoutSeconds

  public init(keychainManager: KeychainManager, localPolishers: BundledLocalPolisherFactories) {
    self.keychainManager = keychainManager
    self.makeEGOnePolisher = localPolishers.egOne
    self.makeS1MiniPolisher = localPolishers.s1Mini
    self.telemetry = .live
  }

  /// Internal-only overload (#1461) — used solely by `RecoveryTextProcessor`
  /// to construct with `.silent`. Not `public`: no external caller should be
  /// able to silence this step's telemetry, so the public API surface stays
  /// exactly what it was before this plan.
  init(
    keychainManager: KeychainManager, localPolishers: BundledLocalPolisherFactories,
    telemetry: TelemetrySeams
  ) {
    self.keychainManager = keychainManager
    self.makeEGOnePolisher = localPolishers.egOne
    self.makeS1MiniPolisher = localPolishers.s1Mini
    self.telemetry = telemetry
  }

  /// Test seam (round 6/7 grounded review) — `evictPreviousOllamaModel`
  /// directly constructed a real `OllamaConnector()`, making a limb-failure
  /// test's outcome depend on whether a local Ollama process happened to be
  /// running. Defaulted to the real call so production is byte-identical;
  /// tests inject a fixed `OllamaEvictOutcome`.
  typealias EvictOllamaModel = @MainActor (String) async -> OllamaEvictOutcome
  var evictOllamaModel: EvictOllamaModel = { modelName in
    await OllamaConnector().evictModel(modelName)
  }

  /// Asks Ollama to unload the named model from memory (fire-and-forget).
  ///
  /// Called by `PipelineSettingsSync` when the user swaps away from an
  /// Ollama model, so the previous model doesn't linger in VRAM and
  /// starve CoreAudio (#286 root cause, #295 mitigation). No-op if
  /// `modelName` is empty. Swallows all errors; only logs.
  ///
  /// #2061: gated on the daemon's own answer before the unload is attempted.
  /// The eviction tracker is seeded from CONFIGURATION — `ollamaModel` defaults
  /// to `qwen2.5:3b` for every install, so merely SELECTING Ollama in the
  /// provider picker armed an eviction for a model the user never installed,
  /// let alone loaded. Switching back out then fired an unload at a daemon that
  /// was never running. Measured over 90 days: 133 users hit
  /// `NSURLErrorCannotConnectToHost` and 39 hit `http_404`, against 27 users who
  /// have ever polished with Ollama at all — and that noise sat at the top of
  /// every "what is failing most" query, burying the genuine stuck-model case
  /// this eviction exists to catch.
  public func evictPreviousOllamaModel(_ modelName: String) async {
    guard !modelName.isEmpty else { return }

    // Reuses the #1305 readiness authority rather than adding a second one.
    // Probed fresh, never cached: the user can quit or start Ollama at any
    // moment.
    //
    // The gate SKIPS ONLY ON PROOF that nothing can be resident, and treats
    // every ambiguous answer as "evict". That asymmetry is the whole safety
    // argument, and it is the same default `PipelineSettingsSync` already
    // applies to an unknown model: a needless unload costs one localhost
    // request, while a skipped real one leaves a model in VRAM, which is the
    // #286 Bluetooth-audio regression.
    //
    // - `.daemonUnreachable` — nothing is listening, so no process holds
    //   weights. Proof. Skip.
    // - `.noModelSelected` — nothing armed (already handled by the guard above).
    // - `.modelMissing` — NOT proof, despite reading like it. `/api/tags` lists
    //   INSTALLED models, and a model can be deleted while still loaded: the
    //   Manage Models delete/refresh flow changes the selection and schedules an
    //   eviction for the model just removed, which by then is absent from tags
    //   and still resident. Skipping there would strand exactly the take that
    //   loaded it (cloud review, PR #2071).
    // - `.serverDown` — something IS listening and did not answer usefully: a
    //   non-2xx, an unparseable body, or a blown 1s deadline. Not proof either,
    //   and a busy daemon is the state a large resident model produces.
    // - `.ready` — installed, so possibly resident. Evict.
    //
    // So the proof set is exactly one answer: no daemon, no weights.
    let readiness = await ollamaReadinessProbe(modelName)
    if Self.evictionIsProvablyUnnecessary(readiness) {
      await AppLogger.shared.log(
        "Ollama eviction skipped: model=\(modelName) reason=\(Self.evictionSkipReason(readiness))",
        level: .info, category: "Ollama")
      return
    }

    let outcome = await evictOllamaModel(modelName)
    // #1177 (Telemetry Bible Phase 8): observe a quiet eviction FAILURE — a model that
    // won't unload lingers in VRAM and has disrupted CoreAudio BT audio (#286). The
    // eviction itself stays fire-and-forget; this only reports the outcome. @MainActor
    // step → direct emit. Fire only on failure (success/skip are non-events). Not
    // reachable from crash-recovery replay (`process()` never calls this), but
    // still routed through the same `.live`/`.silent` seam for consistency.
    if outcome.result == "failed" {
      telemetry.limbFailureObserved(
        "ollama", "evict", "failed", outcome.reason, outcome.durationMs)
    }
  }

  /// Log label for a skipped eviction (#2061). A closed set over the readiness
  /// enum, exhaustive by construction so a future readiness case has to name
  /// itself here rather than silently joining an existing bucket.
  static func evictionSkipReason(_ readiness: OllamaReadiness) -> String {
    switch readiness {
    case .ready: return "ready"
    case .daemonUnreachable: return "daemon_unreachable"
    case .serverDown: return "daemon_answered_unusably"
    case .modelMissing: return "model_not_installed"
    case .noModelSelected: return "no_model_armed"
    }
  }

  /// Is skipping the unload PROVABLY safe (#2061)?
  ///
  /// True only where no process can be holding weights. That is a narrower set
  /// than it first appears, and both narrowings came from review:
  ///
  /// - `.serverDown` is not proof — it covers a non-2xx, an unparseable body,
  ///   and a blown deadline, all of which mean a daemon IS there.
  /// - `.modelMissing` is not proof either — tags lists INSTALLED models, and
  ///   deleting a loaded model removes it from tags while it stays resident.
  ///
  /// Exhaustive with no `default`, so a new `OllamaReadiness` case has to state
  /// which side it falls on rather than silently inheriting "safe to skip" —
  /// the direction that costs a #286 regression rather than one localhost
  /// request.
  static func evictionIsProvablyUnnecessary(_ readiness: OllamaReadiness) -> Bool {
    switch readiness {
    case .daemonUnreachable, .noModelSelected:
      return true
    case .ready, .serverDown, .modelMissing:
      return false
    }
  }

  /// Warm the configured LLM provider for the upcoming session — parity
  /// with the old Parakeet pipeline (TP:708-713) which warmed polish
  /// while ASR was still running so the post-ASR polish step did not
  /// pay the cold-start penalty. The app-level warm at launch /
  /// foreground (`AppLifecycleCoordinator.swift:200`/256) is enough on
  /// short-idle sessions; this per-session refresh restores parity for
  /// long-idle paths. No-op when polish is disabled.
  public func preWarm() {
    guard isEnabled else { return }
    LLMNetworkSession.shared.preWarmModel(
      provider: llmProvider,
      model: llmModel,
      keychainManager: keychainManager,
      cloudModelList: cloudModelList,
      openAIAuth: openAIAuth
    )
  }

  // MARK: - Apple session prepared at key-up (#3195)

  /// Builds and prewarms the Apple session for an expected language. Returns the
  /// connector's `AFMPreparedSession` (typed `any Sendable` because the carrier is
  /// macOS 26 only and this step is not), or nil where Apple polish cannot run.
  /// `internal` so tests can control its timing without the on-device model.
  typealias AFMSessionPreparer = @Sendable (String?) async throws -> (any Sendable)?
  var prepareAFMSession: AFMSessionPreparer = { language in
    #if canImport(FoundationModels)
      guard #available(macOS 26.0, *) else { return nil }
      return try await AppleIntelligenceConnector().prepareSession(detectedLanguage: language)
    #else
      return nil
    #endif
  }

  /// The one take the slot belongs to, the prepared session once ready, the
  /// preparation still running, and a generation that invalidates late completions.
  private var afmPrewarmTakeID: String?
  private var afmPrewarmPrepared: (any Sendable)?
  private(set) var afmPrewarmTask: Task<Void, Never>?
  private var afmPrewarmGeneration = 0
  package var onAFMPrewarmResolvedForTesting: (@MainActor (String) -> Void)?

  /// Start preparing the Apple session for `takeID` (called at key-up, B3). Replaces
  /// any earlier slot. Does nothing unless Apple Intelligence is the provider. Never
  /// suspends the caller: preparation runs in a task, and its result is installed only
  /// if the same take and request are still current. `expectedDetectedLanguage` is the
  /// locked language code, or nil for automatic (English, no language clause).
  package func beginAFMPrewarm(takeID: String, expectedDetectedLanguage: String?) {
    clearAFMPrewarm()
    guard llmProvider == .appleIntelligence else {
      onAFMPrewarmResolvedForTesting?(takeID)
      return
    }
    afmPrewarmGeneration += 1
    let generation = afmPrewarmGeneration
    afmPrewarmTakeID = takeID
    let prepare = prepareAFMSession
    afmPrewarmTask = Task { [weak self] in
      let prepared = try? await prepare(expectedDetectedLanguage)
      defer { self?.onAFMPrewarmResolvedForTesting?(takeID) }
      guard let self, !Task.isCancelled, self.afmPrewarmGeneration == generation,
        self.afmPrewarmTakeID == takeID
      else { return }
      self.afmPrewarmPrepared = prepared
      self.afmPrewarmTask = nil
    }
  }

  /// Drop the slot and cancel a preparation still running. With a `takeID`, only
  /// that take's slot is dropped, so an old take can never clear a newer one.
  package func clearAFMPrewarm(for takeID: String? = nil) {
    if let takeID, takeID != afmPrewarmTakeID { return }
    afmPrewarmTask?.cancel()
    afmPrewarmTask = nil
    afmPrewarmPrepared = nil
    afmPrewarmTakeID = nil
    afmPrewarmGeneration += 1
  }

  /// Take the slot for this take: synchronous, so it happens before `process()`
  /// first suspends and no second call can claim the same session. Only an exact,
  /// non-nil take id matches; a file import (nil id) or another take leaves the slot
  /// alone. A preparation still running is cancelled and polish builds fresh.
  func claimAFMPrewarm(takeID: String?) -> (any Sendable)? {
    guard let takeID, takeID == afmPrewarmTakeID else { return nil }
    let prepared = afmPrewarmPrepared
    clearAFMPrewarm()
    return prepared
  }

  /// The Apple polish call: the concrete connector gets the claimed session through
  /// its package overload; an injected test polisher keeps the protocol method.
  private static func polishApple(
    _ polisher: any TranscriptPolisher, text: String, instructions: PolishInstructions,
    config: LLMProviderConfig, onToken: (@Sendable (String) -> Void)?,
    claimed: (any Sendable)?
  ) async throws -> (LLMResult, AppleIntelligenceConnector.AFMPrewarmOutcome?) {
    #if canImport(FoundationModels)
      if #available(macOS 26.0, *), let apple = polisher as? AppleIntelligenceConnector {
        let out = try await apple.polish(
          text: text, config: config,
          prepared: claimed as? AppleIntelligenceConnector.AFMPreparedSession)
        return (out.result, out.prewarm)
      }
    #endif
    let result = try await polisher.polish(
      text: text, instructions: instructions, config: config, onToken: onToken)
    return (result, nil)
  }

  package var polishClaimedAFMSessionForTesting:
    (
      @Sendable (String, (any Sendable)?) async throws -> (
        LLMResult, AppleIntelligenceConnector.AFMPrewarmOutcome
      )
    )?

  package var appleDeadlineExecutor:
    @MainActor (
      Double,
      @escaping @Sendable () async -> Result<
        (LLMResult, AppleIntelligenceConnector.AFMPrewarmOutcome?), any Error
      >
    ) async -> Result<(LLMResult, AppleIntelligenceConnector.AFMPrewarmOutcome?), any Error>? = {
      seconds, operation in
      await withDeadline(seconds: seconds, operation: operation)
    }

  /// #5026: Apple's call returns at the deadline whether or not it honors cancellation, then
  /// throws `TimeoutError` (the runner's silent skip). An abandoned call runs to its own end and
  /// its result is dropped here. Cancelling this step still cancels the call.
  private func polishAppleWithinDeadline(
    _ polisher: any TranscriptPolisher, text: String, instructions: PolishInstructions,
    config: LLMProviderConfig, claimed: (any Sendable)?
  ) async throws -> (LLMResult, AppleIntelligenceConnector.AFMPrewarmOutcome?) {
    let seconds = appleDeadlineSecondsForTesting ?? Self.appleBudgetSeconds
    if appleDeadlineSecondsForTesting != nil {
      await AppLogger.shared.log(
        "Apple polish deadline overridden for testing: \(seconds)s", level: .info, category: "LLM")
    }
    try Task.checkCancellation()
    let testOverride = polishClaimedAFMSessionForTesting
    // The Apple connector never calls `onToken`, so none is passed to the abandonable call.
    let call = Task { @MainActor in
      try Task.checkCancellation()
      if let testOverride {
        let out = try await testOverride(text, claimed)
        return (out.0, Optional(out.1))
      }
      return try await Self.polishApple(
        polisher, text: text, instructions: instructions, config: config, onToken: nil,
        claimed: claimed)
    }
    // Every exit stops the call: the deadline, a cancel, and a cancel that lands between them.
    defer { call.cancel() }
    let runWithinDeadline = appleDeadlineExecutor
    let outcome = await withTaskCancellationHandler {
      await runWithinDeadline(seconds) { await call.result }
    } onCancel: {
      call.cancel()
    }
    try Task.checkCancellation()
    guard let outcome else { throw TimeoutError(seconds: seconds) }
    return try outcome.get()
  }

  /// Minimum word count to send to the LLM (Latin/Cyrillic/Indic/Arabic etc).
  /// Transcripts at or below this threshold are passed through verbatim — LLMs
  /// hallucinate on ultra-short input (e.g., "Yeah" → a full essay). See ew-zr4.
  private static let minWordsForPolish = 3

  /// Minimum character count for CJK/Thai/Lao scripts which don't use spaces.
  /// Japanese/Chinese word-counting treats a 31-char sentence as 2 words,
  /// which would wrongly short-circuit polish. Character-count is the correct
  /// gate for non-whitespace-segmented scripts. 10 chars ≈ a short utterance.
  private static let minCharsForCJKPolish = 10

  /// #3111: the EG-1 language-naming decision for this take, from the language facts the
  /// runner froze from the RAW text before any cleanup step ran. One call site per reader,
  /// one function, so the prompt and anything that reports it cannot disagree.
  static func egOneLanguageDecision(_ context: TextProcessingContext)
    -> EGOneLanguageNaming.Decision
  {
    EGOneLanguageNaming.decide(
      textLanguage: context.textLanguage, resolvedLanguage: context.language,
      source: context.languageSource)
  }

  /// The too-short skip's return value: text untouched, AI fields nil (#1022).
  private static func bypassedContext(_ context: TextProcessingContext) -> TextProcessingContext {
    var ctx = context
    // #2648: says so out loud, because a bypass and a silent failure are the
    // same shape from outside.
    ctx.polishWasBypassed = true
    ctx.polishedText = nil
    ctx.acceptedTranslationTarget = nil
    ctx.llmProvider = nil
    ctx.llmModel = nil
    // #1914: nothing polished, so there is no completed remoteness fact to carry.
    // Cleared rather than left alone because this returns the CALLER's context,
    // and a value arriving here could otherwise ride a bypass into telemetry.
    ctx.polishRanRemote = nil
    // #4473: nothing was polished, so no size and no engine report ride a bypass either.
    ctx.polishModelSize = nil
    ctx.polishLocalDecode = nil
    // #5393: nothing was polished, so no fast-lane outcome either.
    ctx.polishFastOutcome = nil
    ctx.polishOpenAIAuth = nil
    // #1948: same reasoning for the route receipt. A stale family riding a bypass would tell
    // `EmojiRestoreStep` that a polish it never saw used the local prompt.
    ctx.promptFamily = nil
    // #3195: nothing was polished, so no prewarm outcome either.
    ctx.afmPrewarmOutcome = nil
    return ctx
  }

  /// #5005: the too-short skip's context, carrying the receipt finalization reads to tell a
  /// true short take from every other reason a Record and translate take stayed untranslated.
  private static func shortBypassedContext(_ context: TextProcessingContext) -> TextProcessingContext {
    var ctx = bypassedContext(context)
    ctx.polishShortBypassed = true
    return ctx
  }

  func bypassIfTooShort(
    _ context: TextProcessingContext, provider: LLMProvider
  ) -> TextProcessingContext? {
    // Short-circuit: ultra-short transcripts get passed through verbatim.
    // LLMs treat 1-3 word inputs as prompts to respond to, not text to clean.
    // Language-aware: CJK/Thai/Lao scripts use char-count since they don't
    // segment words with whitespace (a 31-char Japanese utterance is 1-2
    // "words" by split, which would wrongly skip polish).
    //
    // The skip is a Bypass (llm-contract): no polish output, no provider
    // stamp — `polishedText != nil` is the UI's "AI was applied" signal
    // (history badge, Enhance visibility), so the bypass must leave it nil
    // (#1022). Fields cleared explicitly so the contract holds even for a
    // caller entering with stale AI fields set.
    guard let shortness = shortnessSkipMessage(context) else { return nil }
    Task {
      await AppLogger.shared.log(shortness, level: .info, category: "LLM")
    }
    let skipReason = PolishSkipReason.tooShort(provider)
    telemetry.recordPolishSkipped(
      skipReason.provider.rawValue, skipReason.telemetryTag, context.takeID,
      provider == .egOne ? polishModelID?.size?.rawValue : nil)
    return Self.shortBypassedContext(context)
  }

  /// Why `context` is too short to ask any model, or nil when it is not. Records nothing: the
  /// chain also asks it before loading a model it would not use (#5537).
  func shortnessSkipMessage(_ context: TextProcessingContext) -> String? {
    let lang = languageDetection?.lang ?? context.language
    if lang.map(LanguageTypes.isUnsegmentedScript) ?? false {
      let charCount = context.text.unicodeScalars.filter { !$0.properties.isWhitespace }.count
      guard charCount < Self.minCharsForCJKPolish else { return nil }
      return
        "LLM polish skipped: transcript too short (\(charCount) chars, minimum \(Self.minCharsForCJKPolish), lang=\(lang ?? "?"))"
    }
    let wordCount = context.text.split(whereSeparator: \.isWhitespace).count
    guard wordCount <= Self.minWordsForPolish else { return nil }
    return
      "LLM polish skipped: transcript too short (\(wordCount) words, minimum \(Self.minWordsForPolish + 1))"
  }

  /// #3438: WHEN this step observed what the setup warnings care about, stamped where it was
  /// observed: Ollama's own check answered (`probeAnsweredAt`); the request was handed to the
  /// connector, which reads the saved key first (`requestStartedAt`); the provider answered or
  /// refused (`requestEndedAt`). Reset at every `process` so one take never reads another's.
  struct SetupObservation: Equatable {
    var probeAnsweredAt: ContinuousClock.Instant?
    /// #4353: when the entry gate found a cloud provider with no model chosen.
    var cloudModelCheckedAt: ContinuousClock.Instant?
    var requestStartedAt: ContinuousClock.Instant?
    var requestEndedAt: ContinuousClock.Instant?
    /// #3988: frozen where the bundled engine was found missing, before the
    /// not-ready skip is thrown; never reconstructed later.
    var outsideStopMiss: OutsideStopContext?
    /// #3988: the wall-clock time of that miss, stamped in the same place.
    var outsideStopMissedAt: Date?
    /// #3988: the outside stop this take is the first to meet.
    var outsideStopRecovery: OutsideStopContext?
  }
  private(set) var setupObservation = SetupObservation()
  /// A take whose model load used the whole budget never reaches `process`, so the chain
  /// clears the previous take's observation before it reads this one's (#5537).
  func beginUnaskedTake() {
    setupObservation = SetupObservation()
  }
  /// #3988: the wall clock an outside-stop miss is stamped with. A seam for tests.
  var wallNow: @MainActor () -> Date = { Date() }

  public func process(_ context: TextProcessingContext) async throws -> TextProcessingContext {
    try await process(context, reportTranslationAdmission: { _ in })
  }

  /// #5005: `reportTranslationAdmission` is called once, just before the prompt is planned, with
  /// the translation target this take actually sends. A local Ollama model reports nil. The
  /// runner keeps that answer for the thrown and timed-out paths, where the step's returned
  /// context never reaches it, so finalization never calls a take that was never asked to
  /// translate a failed translation.
  func process(
    _ context: TextProcessingContext,
    reportTranslationAdmission: @MainActor (DictationTranslationTarget?) -> Void
  ) async throws -> TextProcessingContext {
    let fileBatchInput = self.fileBatchInput
    setupObservation = SetupObservation()
    // #3105: every caller (live take, file-import part, re-polish, recovery
    // replay) holds the bundled server through the actual inference. A live
    // take deliberately takes no hold at recording start: that would put an
    // actor hop on the heart path before audio. A server change during the
    // recording is answered here, as the limb's existing skip. A file import
    // also holds for its whole run (`LocalPolishRuntimeSet.holdForImport`).
    var inferenceLease: (runtime: any EGOneLeaseProviding, lease: LocalPolishServerLease)?
    defer {
      if let inferenceLease {
        Task { await inferenceLease.runtime.releaseLocalServerLease(inferenceLease.lease) }
      }
    }
    onWillProcess?()
    // #827 PR-8: snapshot the mutable provider/model at entry. process()
    // suspends at the polish await, so every read after it must come from
    // these locals or the post-await reads could tear
    // (provider/model attribution in ctx, the family label, and the two
    // telemetry helpers). Mirrors WordCorrectionStep's entry snapshot. Every
    // read below uses these locals, never `self`, so reentrancy cannot tear it.
    let provider = llmProvider
    let model = llmModel
    let localModel = polishModelID
    let usesDirectCloud = CloudModelMemory.cloudProviders.contains(provider)
    let translationTarget: DictationTranslationTarget? = context.requestedTranslationTarget.flatMap
    { target in
      provider.supportsDictationTranslation && !target.matchesSpokenLanguage(context.language)
        ? target : nil
    }
    // #4353 D6: the operation's cloud model list, read with provider and model; every request
    // policy below (thinking, connector body, chat preflight) comes from this local.
    let cloudModelList = cloudModelList
    let fasterPolish = fasterPolish
    // Separate from usage telemetry: import/recovery's silent seam must not hide a crash.
    let diagnosticOperation = SentryBreadcrumb.beginPolishOperation(
      provider: provider, model: model)
    defer { SentryBreadcrumb.endPolishOperation(diagnosticOperation) }
    let s1Control = s1Control
    // #3195: claimed here, before the first suspension, so the session prepared for
    // this take is used at most once. A `${transcript}` template never uses it.
    let claimedAFMSession: (any Sendable)? = {
      let claimed = claimAFMPrewarm(takeID: context.takeID)
      guard provider == .appleIntelligence,
        !polishInstructions.systemPrompt.contains("${transcript}")
      else { return nil }
      return claimed
    }()
    telemetry.breadcrumbStarted(
      "LLM polish started",
      [
        "provider": provider.rawValue,
        "model": model,
      ])

    if let bypassed = bypassIfTooShort(context, provider: provider) { return bypassed }

    // #4353 D3: a cloud provider with no model chosen. Checked on the entry snapshot, after
    // the short-text bypass (a too-short take stays a quiet bypass, as for every provider)
    // and BEFORE any key read, connector or request. A surfaced skip: the runner keeps the
    // deterministic text and shows the skipped notice.
    if usesDirectCloud, model.isEmpty {
      setupObservation.cloudModelCheckedAt = .now
      throw LLMError.cloudModelNotSelected(provider)
    }

    Task {
      await AppLogger.shared.log(
        "LLM polish requested: provider=\(provider.rawValue), model=\(model)",
        level: .verbose, category: "LLM"
      )
    }

    // #1305: Ollama readiness preflight — mirror of the `.egOne` gate below,
    // sitting exactly where "a polish attempt for this provider is about to
    // start" is knowable and BEFORE any polisher construction or connector
    // retry loop. Not-ready is a SURFACED SKIP (notice yes, Sentry no —
    // TextProcessingRunner owns that policy), so the user gets raw text
    // essentially instantly instead of ~4s of doomed retries (#1305 root
    // symptom). The probe uses the entry-snapshot `model`, so a mid-polish
    // settings change cannot tear it; the answer is per-attempt truth, never
    // cached across dictations.
    // #1914: the probe's `.ready` carries the daemon's own facts about THIS
    // model. Bound explicitly rather than matched with a bare `case .ready:` —
    // Swift permits ignoring an associated value, so nothing in the compiler
    // notices if this binding is dropped and every model silently falls back to
    // the tight budget again. `OllamaReadinessGateTests` is what catches that,
    // and its mutation control was run to prove it does.
    //
    // Scoped to this one attempt and never cached: `preflightReadiness`'s own
    // contract forbids reuse across dictations, because the user can sign out of
    // Ollama or swap a model at any time.
    //
    // Deliberately a NON-OPTIONAL `let` with no default. An optional plus `??
    // false` would reintroduce the exact defect this chunk removes: drop the
    // binding and every model silently falls back to the tight budget, compiling
    // cleanly. Here Swift's definite-initialization makes that a COMPILE error
    // instead — every path that reaches the polish request must have assigned
    // it, and the three not-ready paths throw before they get there.
    //
    // #1914 Chunk 7: `ollamaRemote` rides the SAME binding, for the same reason.
    // It is `Bool?` rather than `Bool` because its third state is real: a
    // non-Ollama attempt has no daemon to ask, and saying `false` there would
    // make the metric mean "local" in one place and "not Ollama" in another.
    let ollamaThinks: Bool?
    let ollamaRemote: Bool?
    if provider == .ollama {
      let readiness = await ollamaReadinessProbe(model)
      setupObservation.probeAnsweredAt = .now
      switch readiness {
      case .ready(let facts):
        // #2884: the daemon reports this model cannot generate (an embedder). Discovery
        // hides it from the picker, so the picker shows no selection and "no polish model
        // is selected" is the true sentence; `.modelUnavailable` would wrongly say it is
        // not downloaded. Unknown (`nil`) stays allowed.
        if facts.generates == false { throw LLMError.localPolishNotReady(.noModelSelected) }
        ollamaThinks = facts.thinks
        ollamaRemote = facts.isRemote
      case .serverDown, .daemonUnreachable:
        // #2061 split these for the EVICTION path, which must know whether
        // weights can still be resident. Polish does not care why the daemon
        // failed to answer — either way there is nothing to polish with — so
        // both keep the single `providerUnreachable` sentence the user already
        // sees. Listed explicitly rather than via `default` so a future case has
        // to be decided here.
        throw LLMError.localPolishNotReady(.providerUnreachable)
      case .modelMissing:
        throw LLMError.localPolishNotReady(.modelUnavailable)
      case .noModelSelected:
        // #1914: distinct from `.modelMissing` all the way to the pill. The
        // user has no selection, so telling them to download a model would send
        // them to fix something that is not broken.
        throw LLMError.localPolishNotReady(.noModelSelected)
      }
    } else {
      // Explicit, not defaulted: a non-Ollama attempt has no daemon to ask, and
      // both values reach only the `.ollama` branches of the two policies below
      // (`outputTokenPolicy` switches on provider; `ollamaThinking` is called
      // only under `provider == .ollama`).
      //
      // `nil`, not `false`, for the same reason `ollamaRemote` is nil here: a
      // reported `false` and "nobody was asked" are different facts, and the
      // three-state on `OllamaModelFacts.thinks` only works if every producer
      // respects the distinction.
      ollamaThinks = nil
      ollamaRemote = nil
    }

    // #4287 PR 3: the same local engine is writing an EnviousMeet summary. Checked here, after
    // the Ollama probe has said whether this request's model runs on this Mac and before any
    // polisher, server lease or request exists; the runner turns it into a skip with a notice.
    if let busy = SummaryEngineClash.busyEngine(
      dictation: provider, dictationOllamaRemote: ollamaRemote,
      runningLocalSummary: runningLocalSummary())
    {
      throw SummaryEngineBusy(provider: busy)
    }

    // #1271: EG-1 resolves its polisher from the live server endpoint, not
    // the keychain-shaped factory. Every unavailability here is a SILENT
    // bypass (`egOneSkipped`), never the surfaced `providerUnavailable` —
    // a local limb that is not ready must degrade to raw text quietly.
    let polisher: any TranscriptPolisher
    // #2649: both bundled-server engines take this path, and they take it for
    // the same reason — the endpoint is live state, not a keychain lookup. What
    // differs is only WHICH runtime answers and WHICH connector reads the reply.
    let localServerHandles:
      (
        runtime: (any EGOneEndpointProviding)?,
        make: (@MainActor (LocalPolishEndpoint) -> any TranscriptPolisher)
      )? =
        switch provider {
        // #4473: the handle of the take's EXACT model, or none.
        case .egOne: (localModel.flatMap { localRuntimes[$0] }, makeEGOnePolisher)
        case .s1Mini: (localModel.flatMap { localRuntimes[$0] }, makeS1MiniPolisher)
        // #2651: enumerated rather than `default:`. nil means "not served by a
        // bundled server", which sends the provider down `makePolisher` and its
        // keychain lookup. A NEW bundled-server engine reaching a `default:`
        // would take the cloud path, ask a keychain for a key that does not
        // exist, and fail as `providerUnavailable` rather than starting.
        case .openAI, .gemini, .claude, .ollama, .appleIntelligence, .egM, .none: nil
        }
    if let handles = localServerHandles {
      guard let runtime = handles.runtime else {
        throw LLMError.localEngineSkipped(.notReady, provider)
      }
      let endpoint: LocalPolishEndpoint?
      if let owner = runtime as? any EGOneLeaseProviding {
        // #3988: admission, endpoint and the outside-stop evidence behind a miss
        // come from ONE decision, frozen here for this take before the skip is
        // thrown. Only a live take (`context.takeID`) can be a stop's recovery take.
        let attempt = await owner.beginPolishAttempt(takeID: context.takeID)
        if case .granted(let lease) = attempt.admission { inferenceLease = (owner, lease) }
        setupObservation.outsideStopRecovery = attempt.recoveryOutsideStop
        if case .granted = attempt.admission, let ready = attempt.endpoint {
          endpoint = ready
        } else {
          setupObservation.outsideStopMiss = attempt.missedOutsideStop
          if attempt.missedOutsideStop != nil { setupObservation.outsideStopMissedAt = wallNow() }
          setupObservation.requestEndedAt = .now
          endpoint = nil
        }
      } else {
        // An endpoint-only runtime owns no process, so it has no stop to report.
        endpoint = await runtime.activeEndpoint()
      }
      guard let endpoint else {
        // Also the answer when ANOTHER model holds the server: the coordinator
        // refuses an endpoint to a non-resident model, so this is the branch
        // that stops a polish being served by different weights. Silent bypass,
        // so the user keeps their deterministic text.
        throw LLMError.localEngineSkipped(.notReady, provider)
      }
      // Context preflight: polish whole or skip whole, never a silent
      // truncation. WORST-CASE on both sides (Codex r15+r16): the output side
      // is the SAME cap the request later sends (`max(text.count, 256)`, r14).
      //
      // #2649 changed the input side from `count` to `utf8.count`, and the
      // difference is the defect rather than a refinement. `String.count`
      // counts GRAPHEMES, so one Japanese character, one emoji or one combining
      // sequence counts as 1 while tokenising to several. That direction is the
      // dangerous one: the guard passes an input the server then cannot fit,
      // which is the silent truncation this check exists to prevent. Bytes are
      // a true upper bound, because no token is shorter than one byte — very
      // conservative for ASCII, which is the safe way to be wrong here.
      //
      // The prompt allowance is 1,536 rather than 256, also measured: EG-1's
      // v2 system prompt alone is 1,147 bytes, so the old constant was already
      // too small for the engine that shipped with it and was only survivable
      // because that engine launches with a 16,384-token window. S1-mini's is
      // 230 bytes and its window is 8,192, where the slack does not exist.
      if Self.exceedsLocalWindow(context.text, contextTokens: endpoint.contextTokens) {
        throw LLMError.localEngineSkipped(.inputTooLong, provider)
      }
      polisher = handles.make(endpoint)
    } else if let made = makePolisher(
      provider, keychainManager, outputClassifierHolder?.classifier, cloudModelList)
    {
      polisher = made
    } else {
      telemetry.captureProviderInitError(LLMError.providerUnavailable)
      throw LLMError.providerUnavailable
    }

    // #5005: Ollama translates only when this take's model gets the cloud prompt (a hosted
    // model). The planner's own family decides, so S1-mini and EG-1 ids keep their training
    // prompts. A local model gets today's same-language prompt and the take is not a
    // translation. This one target feeds the prompt, the output budget, the chatter strip and
    // acceptance.
    let effectiveTarget =
      provider == .ollama
        && DefaultPromptPlanner.family(
          for: provider, modelID: model, ollamaIsRemote: ollamaRemote,
          egOneFamily: .egOneFixed) != .cloudFixed
      ? nil : translationTarget
    let config = providerConfig(
      context: context, provider: provider, model: model, cloudModelList: cloudModelList,
      ollamaThinks: ollamaThinks, translating: effectiveTarget != nil,
      fasterPolish: fasterPolish)
    let outputTokens = config.outputTokens
    let thinking = config.thinking

    // #1710 request-shape receipt for Live UAT: policy only, never content.
    // #1770 makes the DIALECT visible here — which wire key we chose, not just
    // its value — because sending the wrong dialect is the defect this receipt
    // now has to be able to prove absent.
    let thinkingReceipt = Self.thinkingReceipt(thinking)
    Task {
      await AppLogger.shared.log(
        "LLM request budget: provider=\(provider.rawValue), model=\(model), "
          + "output_tokens=\(outputTokens), thinking=\(thinkingReceipt)",
        level: .info, category: "LLM"
      )
    }

    // Apple Intelligence: own prompt path (out of scope for the planner). The
    // connector builds its whole on-device prompt itself and reads no caller
    // prompt text (#3195), so the dictation always travels as `text`: a
    // `${transcript}` template substituted into the instructions would reach
    // the model as an empty transcript.
    if provider == .appleIntelligence {
      let userText = context.text
      let resolvedInstructions = polishInstructions
      // Let `LLMError.unsupportedInputLanguage` and
      // `LLMError.outputLanguageDrift` propagate. The live dictation
      // path (TextProcessingRunner) treats them as silent skips; standalone
      // callers (crash-recovery's RecoveryTextProcessor, #1063) catch and fall
      // back to raw. Either way the transcript is never mislabeled AI-polished.
      let llmStart = CFAbsoluteTimeGetCurrent()
      let result: LLMResult
      let prewarmOutcome: AppleIntelligenceConnector.AFMPrewarmOutcome?
      // #1454: the Apple path stamps the request window like every other path, so the setup
      // observation (`observationStamp`) reads a real stamp for the Apple evidence arms.
      onRequest?(context)
      setupObservation.requestStartedAt = .now
      do {
        (result, prewarmOutcome) = try await polishAppleWithinDeadline(
          polisher, text: userText, instructions: resolvedInstructions, config: config,
          claimed: claimedAFMSession)
        setupObservation.requestEndedAt = .now
      } catch let afmErr as AFMPolishError {
        setupObservation.requestEndedAt = .now
        // #1448/#1461: some AFM errors classified silent by TextProcessingRunner
        // (outputLanguageDrift always; frameworkUnavailable when it reaches this
        // wrapped path via AppleIntelligenceConnector.resolveAssembly's defensive
        // re-check) were STILL raising a live alerting Sentry event here,
        // unconditionally, contradicting their own "silent" classification. Same
        // check the runner uses (PolishSkipReason.init?(silentLLMError:)) — one
        // authority, two readers — so this cannot drift out of agreement with the
        // runner's classification the way a second hardcoded special case would.
        if let llmError = afmErr.underlying as? LLMError,
          PolishSkipReason(silentLLMError: llmError) != nil
        {
          throw llmError
        }
        telemetry.captureAFMPolishError(afmErr.underlying)
        throw afmErr.underlying
      } catch {
        setupObservation.requestEndedAt = .now
        throw error
      }
      let llmEnd = CFAbsoluteTimeGetCurrent()
      logPolishCompletion(
        result: result, duration: llmEnd - llmStart, provider: provider, model: model,
        afmPrewarm: context.takeID == nil ? nil : prewarmOutcome?.rawValue)
      let validation = validatePolishOutput(
        polished: result.polishedText, original: context.text, mode: .message,
        provider: provider, model: model
      )
      let validatedText = validation.text
      var ctx = context
      ctx.polishedText = validatedText
      ctx.polishValidatorGuard = validation.guardName
      ctx.symbolTokens = validation.symbolTokens
      ctx.llmProvider = provider.rawValue
      ctx.llmModel = model
      ctx.polishMetadata = result.polishMetadata
      ctx.afmPrewarmOutcome = context.takeID == nil ? nil : prewarmOutcome
      ctx.pipelineFellBackToRaw =
        (result.polishMetadata?.filterFellBackToRaw ?? false) || (validatedText == context.text)
      // #1050: honest disaggregation of the boolean above. Invariant:
      // (reason != nil) == pipelineFellBackToRaw (the existing line is left
      // untouched — `pipelineFellBackToRaw` also feeds `itnFloorDelivered`).
      ctx.polishFallbackReason = Self.polishFallbackReason(
        filterFellBackToRaw: result.polishMetadata?.filterFellBackToRaw ?? false,
        postFilterOutput: result.polishedText,
        validatedText: validatedText,
        originalText: context.text)
      return ctx
    }

    // All other providers: PromptPlanner path.

    // Multilingual v1 (W3): snapshot the active vocabulary at construction
    // time so the planner/builders see a stable list even if the user edits
    // custom words mid-polish. Migration default: all entries tagged global.
    let vocabularySnapshot = PromptVocabulary.fromLegacy(polishVocabulary.terms)

    // #3111: decided ONCE per polish, for the prompt and the hint alike. The English-stretch
    // scan reads the text EG-1 is about to receive, runs only when a name would otherwise be
    // sent, and runs off the main actor.
    var egOneDecision: EGOneLanguageNaming.Decision?
    if provider == .egOne {
      let preliminary = Self.egOneLanguageDecision(context)
      if case .named = preliminary {
        let scanner = englishStretchScanner
        let text = context.text
        let scan = await Task.detached(priority: .userInitiated) { scanner(text) }.value
        egOneDecision = EGOneLanguageNaming.applying(scan, to: preliminary)
      } else {
        egOneDecision = preliminary
      }
    }

    reportTranslationAdmission(effectiveTarget)
    let plan = promptPlan(
      context: context, provider: provider, model: model, ollamaRemote: ollamaRemote,
      s1Control: s1Control, vocabularySnapshot: vocabularySnapshot,
      namedLanguage: egOneDecision?.namedLanguage, translationTarget: effectiveTarget)
    let envelope: PromptEnvelope
    if let batch = fileBatchInput {
      guard provider == batch.members[0].provider, model == batch.members[0].model,
        context.text == batch.text, context.fileBatchCompletionID == nil,
        Self.sameConfig(config, batch.members[0].config),
        plan.family == .cloudFixed,
        plan.envelope.asSingleTurn()?.system == batch.members[0].system
      else { throw LLMError.requestFailed("Incompatible file cleanup batch") }
      envelope = PromptEnvelope(
        messages: plan.envelope.messages.map { message in
          PromptMessage(
            role: message.role,
            content: message.content
              + (message.role == .system
                ? SectionEnvelope.addendum(count: batch.members.count) : ""))
        })
    } else {
      envelope = plan.envelope
    }

    // #1948 content-free routing receipt. `prompt_family` otherwise exists only inside the
    // Sentry breadcrumb below, which Live UAT cannot read — so without this line the UAT
    // verdict for "did this model get the right prompt" is unobservable. Policy and sizes
    // only, never transcript or prompt content.
    let systemChars =
      envelope.messages.first(where: { $0.role == .system })?.content.count ?? 0
    // #2649: the control line is three closed-enum policy values, never content,
    // and it is the only way Live UAT can see which picks reached the model.
    // Logged only for the family that reads it, so other engines' lines do not
    // carry a field that means nothing to them.
    let controlReceipt =
      plan.family == .s1ControlLine ? ", control_line=\(s1Control.controlLine)" : ""
    // #3111: the instruction EG-1's named-language family selected, recorded once the prompt
    // is PLANNED and before the model is asked, so a timeout still reports it and an early
    // exit (disabled, too short, server unavailable, preflight refused) never does. A closed
    // vocabulary, never the language code or any text.
    var languageHintReceipt = ""
    // Only the decision the prompt was built from is ever reported; a missing one records
    // nothing rather than a recomputed answer the prompt never saw.
    if provider == .egOne, plan.family == .egOneEnvelopeNamedLanguage, let egOneDecision {
      let hint = egOneDecision.hint
      languageHintReceipt = ", polish_language_hint=\(hint)"
      if let takeID = context.takeID { telemetry.recordPolishLanguageHint(takeID, hint) }
    }
    Task {
      await AppLogger.shared.log(
        "LLM prompt route: provider=\(provider.rawValue), model=\(model), "
          + "prompt_family=\(plan.family.rawValue), system_chars=\(systemChars)"
          + controlReceipt + languageHintReceipt,
        level: .info, category: "LLM"
      )
    }

    let llmStart = CFAbsoluteTimeGetCurrent()
    let response: LLMResult
    onRequest?(context)
    setupObservation.requestStartedAt = .now
    do {
      response = try await polisher.polish(
        envelope: envelope,
        config: config,
        onToken: onToken
      )
      setupObservation.requestEndedAt = .now
    } catch LLMError.egOneSkipped(let reason) {
      setupObservation.requestEndedAt = .now
      // #2649 (cloud review): the connectors share one transport and throw one
      // error; the ENGINE is this step's entry snapshot, stamped here so the
      // runner attributes the skip without a snapshot of its own (#1448).
      // #5646: the take had a ready endpoint and ready clears the pause record, so an
      // answer here means the app paused the server during this request: a miss, not a crash.
      if reason == .crashed, let owner = inferenceLease?.runtime,
        let miss = await owner.memoryPauseMiss()
      {
        setupObservation.outsideStopMiss = miss
        setupObservation.outsideStopMissedAt = wallNow()
        throw LLMError.localEngineSkipped(.notReady, provider)
      }
      throw LLMError.localEngineSkipped(reason, provider)
    } catch {
      setupObservation.requestEndedAt = .now
      throw error
    }
    // This source-owning boundary replaces connector chatter stripping. Native
    // cleaned-empty skips still precede completion breadcrumbs and warmth stamps.
    // An opening translated into another language won't match the source words.
    // #5005: Ollama (at its token cap) and Gemini (no finish reason, or CONTINUATION) mark an
    // unfinished reply but return it; a partial translation would paste as if complete, since
    // the same-language length checks do not run on a translation. OpenAI and Claude reject
    // their capped replies in the connector.
    if effectiveTarget != nil && response.stoppedEarly {
      throw LLMError.classified(.outputTruncated)
    }
    let result =
      effectiveTarget == nil
      ? try response.removingModelChatter(dictation: context.text, provider: provider)
      : response
    let llmEnd = CFAbsoluteTimeGetCurrent()

    logPolishCompletion(
      result: result, duration: llmEnd - llmStart,
      provider: provider, model: model,
      extraData: [
        "polish_mode": plan.mode.rawValue,
        // #1948: read the family the planner actually used. This used to re-derive it from
        // (provider, model), which could report a family that was never sent.
        "prompt_family": plan.family.rawValue,
      ])

    // #2093: the round trip completed, so this (provider, model) is warm and the
    // next take inside the window needs no warm-up request. Without this call
    // the gate in `LLMNetworkSession` could only ever be satisfied by a warm-up
    // warming itself, which is the state-with-no-producer review caught.
    //
    // Placed on the COMPLETED round trip, deliberately, not on a "good" answer:
    // warmth is a property of the transport and the provider's model routing, so
    // a validator discard a few lines below still counts — the connection and the
    // route were exercised. Every path that did NOT complete a round trip (throw,
    // timeout, empty response) exits before here and records nothing.
    // `recordPolishSuccess` itself ignores providers whose policy is `.never`.
    LLMNetworkSession.shared.recordPolishSuccess(provider: provider, model: model)

    if let batch = fileBatchInput {
      guard
        let sections = SectionEnvelope.unwrap(result.polishedText, expected: batch.members.count)
      else { throw LLMError.requestFailed("Invalid file cleanup section mapping") }
      let contexts = try zip(batch.members, sections).map { member, text in
        try finishResult(
          LLMResult(polishedText: text, polishMetadata: result.polishMetadata),
          context: member.context, mode: member.mode, provider: provider, model: model,
          ollamaRemote: nil, family: .cloudFixed, policy: .batchPiece)
      }
      fileBatchOutput = (batch.id, contexts)
      var completed = context
      completed.fileBatchCompletionID = batch.id
      return completed
    }

    return finishCleanedResult(
      result, context: context, mode: plan.mode, provider: provider, model: model,
      ollamaRemote: ollamaRemote, family: plan.family, translationTarget: effectiveTarget)
  }

  private func promptPlan(
    context: TextProcessingContext, provider: LLMProvider, model: String,
    ollamaRemote: Bool?, s1Control: S1ControlSettings, vocabularySnapshot: PromptVocabulary,
    namedLanguage: String?, translationTarget: DictationTranslationTarget?
  ) -> PolishPlan {
    let input = PromptBuildInput(
      transcript: context.text,
      provider: provider,
      modelID: model,
      appName: context.targetAppName,
      // #2614: the builders' contract is "populated ONLY when the session
      // language is locked" (`CloudFixedPromptBuilder.swift`,
      // `LocalFixedPromptBuilder.swift`). The context now carries a RESOLVED
      // language, so pass it through only for a lock — or for a legacy context
      // that never went through the resolver (`languageSource == nil`), where
      // `language` still means the lock. The unconditional no-translate rule
      // already covers Automatic.
      language: context.languageSource == nil || context.languageSource == .locked
        ? context.language : nil,
      polishVocabulary: polishVocabulary,
      customVocabulary: vocabularySnapshot,
      languageDetection: languageDetection,
      backend: backend,
      // #1948: the daemon-reported execution location decides which Ollama prompt is sent.
      // Already captured for this attempt at the readiness probe above; nil for every
      // non-Ollama provider, which routes nothing.
      ollamaIsRemote: ollamaRemote,
      s1Control: s1Control,
      // #3111: native EG-1 only, and only when the raw text itself names a measured
      // language that no lock or engine answer contradicts. Nil sends today's prompt.
      namedLanguage: namedLanguage,
      translationTarget: translationTarget
    )
    return promptPlanner.plan(input: input)

  }

  /// `fasterPolish` (#5393) is false for file-batch configs: a batch never asks for the fast lane.
  private func providerConfig(
    context: TextProcessingContext, provider: LLMProvider, model: String,
    cloudModelList: CloudModelList?, ollamaThinks: Bool?, translating: Bool = false,
    fasterPolish: Bool = false
  ) -> LLMProviderConfig {
    let onPlan = provider == .openAI && openAIAuth == .chatGPTPlan
    let keychainId: String? =
      switch provider {
      case .openAI: openAIAuth == .apiKey ? KeychainManager.openAIKeyID : nil
      case .gemini: KeychainManager.geminiKeyID
      case .claude: KeychainManager.claudeKeyID
      // #2651: enumerated rather than `default:`. These providers hold no API
      // key, so nil is the true answer. A NEW key-carrying provider reaching a
      // `default:` would silently send no key.
      case .ollama, .appleIntelligence, .egOne, .egM, .s1Mini, .none: nil
      }

    // Resolved from the ENTRY snapshot, never from `self` — this function's
    // own contract above ("every read below uses these locals") applies to the
    // thinking value too, so the request, the deadline and the telemetry all
    // describe one model. (#1770 verified that no production code mutates
    // these three on a live step: PipelineSettingsSync no-ops all of them and
    // the values are frozen per recording. The discipline is kept because
    // internal consistency should not depend on an invariant held elsewhere.)
    //
    // #1914: Ollama is the one provider whose thinking answer is OBSERVED per
    // attempt rather than looked up. `LLMModelCapabilities` is documented
    // "Static knowledge, deliberately" and keys off a model NAME, so a live
    // `/api/tags` fact has no business in it — the daemon's answer is routed
    // straight from the attempt's facts to the request instead. Every other
    // provider keeps the static resolution unchanged.
    let thinking: ResolvedThinking? =
      provider == .ollama
      ? Self.ollamaThinking(thinks: ollamaThinks)
      : Self.resolveThinking(
        control: provider.modelCapabilities(model: model, list: cloudModelList).thinkingControl
      )
    let outputTokens = Self.outputTokenPolicy(
      provider: provider, textCount: context.text.count,
      thinks: ollamaThinks, translating: translating)

    // Prefer live LID but fall back to the context's persisted language so
    // standalone callers that clear `languageDetection` (crash-recovery's
    // `RecoveryTextProcessor`, #1063) still hit the Apple Intelligence preflight
    // gate and language-aware prompt. LOAD-BEARING — do not remove this fallback
    // (the only previous caller was the deleted re-polish service, but recovery
    // relies on the same path).
    let detectedLanguage = languageDetection?.lang ?? context.language

    return LLMProviderConfig(
      model: model,
      apiKeyKeychainId: keychainId,
      outputTokens: outputTokens,
      temperature: 0,
      thinking: thinking,
      detectedLanguage: detectedLanguage,
      // #5394: the ChatGPT plan refuses the fast lane.
      fastAttempt: fasterPolish && !onPlan
        && provider.allowsFastMode(model: model, list: cloudModelList)
        ? FastAttempt(budgetSeconds: Self.fastAttemptBudgetSeconds(maxDuration(for: context)))
        : nil,
      openAIAuth: onPlan ? .chatGPTPlan : .apiKey
    )

  }

  /// #5393: the fast lane gets one third of the polish budget, so the standard request that
  /// follows a slow or failed fast attempt keeps at least two thirds of it.
  static func fastAttemptBudgetSeconds(_ polishBudget: Duration) -> Double {
    let parts = polishBudget.components
    return (Double(parts.seconds) + Double(parts.attoseconds) / 1e18) / 3
  }

  /// Ordinary calls keep their existing validation. File-batch pieces omit only the
  /// length heuristics rejected for batching; this is not a semantic quality judge.
  enum ResultPolicy: Equatable { case ordinary, batchPiece }

  func finishResult(
    _ result: LLMResult, context: TextProcessingContext, mode: PolishMode,
    provider: LLMProvider, model: String, ollamaRemote: Bool?, family: PromptFamily,
    policy: ResultPolicy = .ordinary
  ) throws -> TextProcessingContext {
    let cleaned = try result.removingModelChatter(dictation: context.text, provider: provider)
    return finishCleanedResult(
      cleaned, context: context, mode: mode, provider: provider, model: model,
      ollamaRemote: ollamaRemote, family: family, policy: policy)
  }

  /// This stage receives a source-cleaned answer, so validation never strips twice.
  private func finishCleanedResult(
    _ result: LLMResult, context: TextProcessingContext, mode: PolishMode,
    provider: LLMProvider, model: String, ollamaRemote: Bool?, family: PromptFamily,
    policy: ResultPolicy = .ordinary, translationTarget: DictationTranslationTarget? = nil
  ) -> TextProcessingContext {
    if policy == .batchPiece,
      result.polishedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      // The request ran but this piece has no usable answer. Keep its prepared floor,
      // without claiming a bypass or a successful per-piece polish.
      var ctx = Self.bypassedContext(context)
      ctx.polishWasBypassed = false
      ctx.polishMetadata = nil
      ctx.pipelineFellBackToRaw = false
      ctx.polishFallbackReason = nil
      ctx.polishValidatorGuard = nil
      ctx.symbolTokens = nil
      return ctx
    }
    let validation = validatePolishOutput(
      polished: result.polishedText,
      original: context.text,
      mode: mode,
      provider: provider, model: model, policy: policy,
      translationTarget: translationTarget,
      sourceLanguageKnown: LanguageNormalizer.baseCode(context.language) != nil
    )
    let validatedText = validation.text

    var ctx = context
    let rejectedTranslation =
      translationTarget != nil
      && (validation.guardName != nil || result.polishMetadata?.filterFellBackToRaw == true
        || validatedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    ctx.polishedText = rejectedTranslation ? nil : validatedText
    ctx.acceptedTranslationTarget = rejectedTranslation ? nil : translationTarget
    ctx.polishValidatorGuard = validation.guardName
    ctx.symbolTokens = validation.symbolTokens
    ctx.llmProvider = provider.rawValue
    ctx.llmModel = model
    // #3195: the prewarm outcome belongs to Apple polish only.
    ctx.afmPrewarmOutcome = nil
    ctx.polishMetadata = result.polishMetadata
    ctx.pipelineFellBackToRaw =
      (result.polishMetadata?.filterFellBackToRaw ?? false) || (validatedText == context.text)
    // #1050: see the AFM path above. Cloud providers leave `polishMetadata` nil,
    // so this reason is nil-degraded downstream in `KernelFinalizationWiring`
    // exactly like `pipelineFellBackToRaw` — kept here only for path symmetry.
    ctx.polishFallbackReason = Self.polishFallbackReason(
      filterFellBackToRaw: result.polishMetadata?.filterFellBackToRaw ?? false,
      postFilterOutput: result.polishedText,
      validatedText: validatedText,
      originalText: context.text)
    // #1914: the only positive stamp site. It sits after `polisher.polish`
    // returned and after `validatePolishOutput`. Every earlier exit leaves the
    // field nil.
    //
    // Finalization owns one later correction: if empty-output recovery clears
    // `polishedText` and reclassifies the result as skipped, it clears this field
    // too. Apple Intelligence cannot reach this stamp because its branch returns
    // above.
    ctx.polishRanRemote = ollamaRemote
    // #4473: same stamp site. The size is the step's frozen model (`setPolish`, set once for
    // the take); the engine report is what the engine sent with THIS answer.
    ctx.polishModelSize = provider == .egOne ? polishModelID?.size?.rawValue : nil
    ctx.polishLocalDecode = result.localDecode
    // #5393: same stamp site: what became of this answer's fast-lane request, nil when none.
    ctx.polishFastOutcome = result.fastPolish
    ctx.polishOpenAIAuth = provider == .openAI ? openAIAuth : nil
    // #1948: same stamp site, same reasoning — set only after a real polish returned.
    ctx.promptFamily = family
    return ctx
  }

  // MARK: - Fallback Reason (#1050)

  /// Disaggregate the conflated `pipelineFellBackToRaw` boolean into an honest
  /// reason for telemetry. Pure + static so it is directly unit-testable
  /// (mirrors the `KernelFinalizationWiring.itnFloorDelivered` precedent).
  ///
  /// - nil → polish CHANGED the text (NOT a fallback; `pipelineFellBackToRaw == false`).
  /// - `guard_discard` → the connector `EnviousOutputFilter` tripped (genuine
  ///   misbehavior caught; `polishMetadata.filterTripped` names which guard).
  /// - `no_change` → the model returned the input unchanged (benign no-op — the
  ///   ~75%-of-fallbacks majority that inflated the headline rate).
  /// - `validator_discard` → the model differed but `validatePolishOutput`
  ///   substituted the original (genuine catch the `filter_tripped` signal cannot see).
  ///
  /// Invariant (locked by a parametric test): `(reason != nil)` equals the real
  /// `filterFellBackToRaw || (validatedText == originalText)`, so this NEVER
  /// changes `pipelineFellBackToRaw` — it only labels it.
  ///
  /// `postFilterOutput` is `result.polishedText`: post-connector-filter,
  /// post-leading-marker-repair, PRE-`validatePolishOutput` (not the raw model
  /// output). On a filter trip it equals the input, so `guard_discard` MUST be
  /// checked first.
  static func polishFallbackReason(
    filterFellBackToRaw: Bool,
    postFilterOutput: String,
    validatedText: String,
    originalText: String
  ) -> String? {
    if filterFellBackToRaw { return "guard_discard" }
    guard validatedText == originalText else { return nil }
    return postFilterOutput == originalText ? "no_change" : "validator_discard"
  }

  // MARK: - Output Validation

  /// What `validatePolishOutput` decided (#3038). `text` is what the pipeline delivers;
  /// `guardName` names the guard that discarded the model's output (`translation_echo`,
  /// `expansion`, `content_drop`, `question_flip`, `symbol_drop`) or is nil when the output stood;
  /// `symbolTokens` is the number of `/word` and `\word` occurrences the ORIGINAL carried when
  /// Guard 4 ran (zero is a measurement), nil when an earlier guard returned first. Counts
  /// and names only, never text (`telemetry-privacy-boundary`).
  struct PolishValidation: Equatable {
    let text: String
    let guardName: String?
    let symbolTokens: Int?
  }

  /// A complete adjacent slash/backslash run with the ordinary characters glued to its right:
  /// `/exit`, `//example`, `\/delimiter`. The whole run is the key, so a polish that drops one
  /// slash of `://` changes the key and is caught (cloud review PR #3040). The text stops at
  /// whitespace, another slash, sentence punctuation, closing brackets and quotes (straight and
  /// typographic, since a model may write “/exit”), guillemets, and markdown emphasis (`*`,
  /// backtick), so a decorated command (`` `/exit` ``, `**and/or**`) yields the same token as
  /// the plain one. A symbol run with no ordinary text after it (`docs/`, `docs//`, `/ exit`)
  /// yields no token and is not guarded. Fragments by design: `https://example.com/docs` is
  /// `{//example, /docs}`, `4/6/2021` is `{/6, /2021}`.
  nonisolated static let symbolTokenPattern = #"[/\\]+[^\s/\\,.;:!?)\]}"'‘’“”«»`*]+"#
  nonisolated private static let symbolTokenRegex = try? NSRegularExpression(
    pattern: symbolTokenPattern)

  /// The symbol tokens of `text`, lower-cased, with how often each occurs. Guard 4 compares
  /// occurrences per token, never the left-hand attachment (a polish that re-spaces or
  /// backticks a command keeps its token): "Run /clear, then run /clear" polished to one
  /// "/clear" lost one, while a polish that repeats a command lost nothing. A regex that
  /// failed to compile would make the guard blind, so it is a build-time constant and the
  /// failure is loud in DEBUG.
  nonisolated static func symbolTokens(in text: String) -> [String: Int] {
    guard let regex = symbolTokenRegex else {
      assertionFailure("symbol token regex failed to compile")
      return [:]
    }
    let ns = text as NSString
    let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
    var counts: [String: Int] = [:]
    for m in matches { counts[ns.substring(with: m.range).lowercased(), default: 0] += 1 }
    return counts
  }

  /// #5005: how often `token` appears in a translation as a whole literal. A translation can
  /// join a URL or path to words with no space (Japanese 「https://example.com/docs」を), so the
  /// token need not stand alone, but it must start its slash run and the next character must
  /// not continue it: neither `/clear-all` nor `//clear` counts as `/clear`. Words joined by a
  /// slash (`tea/coffee`) cannot be told apart from a relative path (`src/docs`), so they are
  /// kept like every other token and a translation that rewrites them falls back.
  nonisolated static func literalOccurrences(of token: String, in text: String) -> Int {
    var count = 0
    var searchStart = text.startIndex
    while let range = text.range(of: token, range: searchStart..<text.endIndex) {
      let previous =
        range.lowerBound > text.startIndex
        ? text[text.index(before: range.lowerBound)] : nil
      let next = range.upperBound < text.endIndex ? text[range.upperBound] : nil
      let continues =
        next.map {
          $0.isASCII && ($0.isLetter || $0.isNumber || "-_~%+=&#@$".contains($0))
        } ?? false
      if !continues && previous != "/" && previous != "\\" { count += 1 }
      searchStart = range.upperBound
    }
    return count
  }

  /// Validate LLM polish output with mode-aware thresholds.
  /// Falls back to original text when the output looks like a hallucination,
  /// content drop, question-to-answer conversion, or (#3038, Guard 4) when it lost a
  /// slash or backslash token the deterministic text carried.
  func validatePolishOutput(
    polished: String, original: String, mode: PolishMode,
    provider: LLMProvider, model: String, policy: ResultPolicy = .ordinary,
    translationTarget: DictationTranslationTarget? = nil, sourceLanguageKnown: Bool = true
  ) -> PolishValidation {
    guard !original.isEmpty else {
      return PolishValidation(text: polished, guardName: nil, symbolTokens: nil)
    }

    // #5005: a translation is a different text in another language, so the length, word-count
    // and question checks below cannot compare it with the source (a correct Japanese, Korean,
    // Vietnamese or Greek translation failed them). It keeps the echo check and the symbol check.
    // Keyed on the requested target, not the source: a take whose spoken language was not
    // detected is still a translation. The echo check alone needs a detected source: with none,
    // an unchanged reply may already be in the target language (French said, French chosen).
    let translating = translationTarget != nil
    if translating, sourceLanguageKnown, polished.utf8.elementsEqual(original.utf8) {
      return PolishValidation(text: original, guardName: "translation_echo", symbolTokens: nil)
    }

    if policy == .ordinary && !translating {
      // Mode-aware thresholds (from plan Appendix C).
      //
      // #1948: ONLY `.message` is reachable in production. `DefaultPromptPlanner` forces it for
      // every family now that `TranscriptAnalyzer` is deleted, and the Apple Intelligence path
      // passes `.message` literally (`:648`), so `.inline` / `.structured` / `.edit` are inert.
      // They are kept rather than deleted because `PolishMode` is a public Core type and the
      // switch must stay exhaustive — not because a caller still selects them. The cost of
      // moving the former `.structured` inputs onto `.message` thresholds was measured before
      // the change rather than assumed: +11 extra fallbacks of 1,690 on `qwen2.5:3b`, +6 on
      // `llama3.2`. If you are here to tune a threshold, tune `.message`; the others describe
      // transcript shapes nothing classifies any more.
      let expansionThreshold: Int
      let contentDropFraction: (numerator: Int, denominator: Int)
      switch mode {
      case .inline:
        expansionThreshold = max(original.count * 3, 150)
        contentDropFraction = (2, 5)  // 40% retention minimum
      case .message:
        expansionThreshold = max(original.count * 3, 200)
        contentDropFraction = (2, 5)
      case .structured:
        expansionThreshold = max(original.count * 4, 300)
        contentDropFraction = (1, 3)  // 33% retention minimum (more aggressive cleanup ok)
      case .edit:
        expansionThreshold = max(original.count * 4, 300)
        contentDropFraction = (1, 3)
      }

      if polished.count > expansionThreshold {
        Task {
          await AppLogger.shared.log(
            "LLM polish validator: expansion \(polished.count)/\(original.count) chars "
              + "exceeds \(expansionThreshold) (mode=\(mode.rawValue)) — falling back "
              + "(provider=\(provider.rawValue), model=\(model))",
            level: .info, category: "LLM"
          )
        }
        return PolishValidation(text: original, guardName: "expansion", symbolTokens: nil)
      }

      // Guard 2: Content drop
      let originalWords = original.split(whereSeparator: \.isWhitespace)
      let polishedWords = polished.split(whereSeparator: \.isWhitespace)
      let dropThreshold =
        (originalWords.count * contentDropFraction.numerator + contentDropFraction.denominator - 1)
        / contentDropFraction.denominator
      if originalWords.count >= 10 && polishedWords.count < dropThreshold {
        Task {
          await AppLogger.shared.log(
            "LLM polish validator: content drop \(polishedWords.count)/\(originalWords.count) words "
              + "(mode=\(mode.rawValue)) — falling back (provider=\(provider.rawValue), model=\(model))",
            level: .info, category: "LLM"
          )
        }
        return PolishValidation(text: original, guardName: "content_drop", symbolTokens: nil)
      }

    }

    if !translating && looksLikeQuestion(original) && !looksLikeQuestion(polished) {
      Task {
        await AppLogger.shared.log(
          "LLM polish validator: question-to-answer conversion detected — "
            + "falling back (provider=\(provider.rawValue), model=\(model))",
          level: .info, category: "LLM"
        )
      }
      return PolishValidation(text: original, guardName: "question_flip", symbolTokens: nil)
    }

    // Guard 4 (#3038): a slash or backslash the deterministic text carried must survive.
    // This validator protects symbols before later finalization, and nothing downstream puts
    // one back: EG-1 rewrote
    // "apples/oranges/bananas" as "apples, oranges, or bananas" and `users\shared` as
    // `users/shared` (#2957). Whole-token presence, lower-cased: `/clear-all` does not stand
    // in for `/clear`; a scheme stripped from a URL (`/example` gone) falls back too, the
    // conservative direction. Occurrences count: one of two identical commands gone is a
    // drop. The fallback delivers the whole deterministic text, like the three guards above.
    let originalTokens = Self.symbolTokens(in: original)
    let total = originalTokens.values.reduce(0, +)
    if total > 0 {
      let polishedTokens = Self.symbolTokens(in: polished)
      let lowerPolished = polished.lowercased()
      let missing = originalTokens.reduce(0) {
        let kept =
          translating
          ? Self.literalOccurrences(of: $1.key, in: lowerPolished)
          : polishedTokens[$1.key] ?? 0
        return $0 + max(0, $1.value - kept)
      }
      if missing > 0 {
        Task {
          await AppLogger.shared.log(
            "LLM polish validator: symbol drop (\(missing) of \(total) slash/backslash tokens "
              + "missing) — falling back (provider=\(provider.rawValue), model=\(model))",
            level: .info, category: "LLM"
          )
        }
        return PolishValidation(text: original, guardName: "symbol_drop", symbolTokens: total)
      }
    }

    return PolishValidation(text: polished, guardName: nil, symbolTokens: total)
  }

  /// Conservative question detection using strong signals only.
  /// Returns true if the text contains `?` or full-width `？`, or starts with an interrogative pattern.
  /// Leading fillers and common preambles are stripped before checking.
  private func looksLikeQuestion(_ text: String) -> Bool {
    if text.contains("?") || text.contains("\u{FF1F}") { return true }

    // Strip leading fillers to find the real sentence start.
    let fillers: Set<String> = ["um", "uh", "so", "like", "well", "okay", "ok"]
    var words = text.lowercased()
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .split(whereSeparator: \.isWhitespace)
      .map(String.init)
    while let first = words.first,
      fillers.contains(first.trimmingCharacters(in: .punctuationCharacters))
    {
      words.removeFirst()
    }
    guard let firstWord = words.first else { return false }

    // Modal/auxiliary verbs at sentence start are always interrogative.
    let auxiliaryStarts: Set<String> = [
      "should", "can", "do", "does", "did", "is", "are", "could", "would",
      "has", "have", "will",
    ]
    if auxiliaryStarts.contains(firstWord) { return true }

    // Wh-words need a following auxiliary to be a question.
    // "How do we..." = question. "How we handle this..." = declarative.
    let whWords: Set<String> = ["how", "what", "where", "when", "who", "why"]
    if whWords.contains(firstWord) {
      let secondWord = words.count > 1 ? words[1] : ""
      let followedByAuxiliary =
        auxiliaryStarts.contains(secondWord)
        || ["many", "much", "long", "often"].contains(secondWord)  // "how many", "how long"
      if followedByAuxiliary { return true }
    }

    // Check for common indirect question preambles.
    let joined = words.prefix(5).joined(separator: " ")
    let indirectPreambles = [
      "i was wondering if",
      "i'm wondering if",
      "wondering if",
      "whether we should",
      "do you know if",
      "is there a",
      "are we",
    ]
    return indirectPreambles.contains { joined.hasPrefix($0) }
  }

  // MARK: - Apple Intelligence Prompt (Compressed Enrichment)

  // MARK: - Telemetry

  private func logPolishCompletion(
    result: LLMResult, duration: Double,
    provider: LLMProvider, model: String,
    extraData: [String: String] = [:],
    /// #3195: app.log only (content-free), for Live UAT; not the Sentry breadcrumb.
    afmPrewarm: String? = nil
  ) {
    var data: [String: String] = [
      "provider": provider.rawValue,
      "model": model,
      "duration_s": String(format: "%.3f", duration),
      "char_count": String(result.polishedText.count),
    ]
    data.merge(extraData) { _, new in new }

    // #4473: the same size and engine report `llm.polish_completed` carries, so a Sentry trail
    // names the size and the engine that answered. Counts stay numbers. The count keys end in
    // `_count`, NOT `_tokens` as in PostHog: Sentry's server-side password filter removes the
    // value of any key that contains "token" (measured on the development proof, 2026-11-11:
    // all three counts arrived null with the remark `@password:filter`).
    var breadcrumbData = data.mapValues { $0 as Any }
    if provider == .egOne, let size = polishModelID?.size {
      breadcrumbData["model_size"] = size.rawValue
    }
    if let decode = result.localDecode {
      breadcrumbData["implementation_actual"] = decode.implementation
      if let n = decode.draftProposedTokens {
        breadcrumbData["draft_proposed_count"] = n
      }
      if let n = decode.draftAcceptedTokens {
        breadcrumbData["draft_accepted_count"] = n
      }
      if let n = decode.emittedTokens {
        breadcrumbData["emitted_count"] = n
      }
    }
    telemetry.breadcrumbCompleted("LLM polish completed", breadcrumbData)
    Task {
      await AppLogger.shared.log(
        "LLM polish complete: \(result.polishedText.count) chars in \(String(format: "%.3f", duration))s "
          + "(provider=\(provider.rawValue), model=\(model)"
          + (afmPrewarm.map { ", afm_prewarm=\($0)" } ?? "") + ")",
        level: .info, category: "PipelineTiming"
      )
    }
  }

  /// #1710 output-token policy: cloud providers that permit it send NO
  /// client ceiling (`.providerDefault`) — the provider's own per-model
  /// maximum applies, so a stale client cap can never truncate a healthy
  /// polish. Local engines and Claude keep explicit caps. Static and pure
  /// for fixture testing.
  nonisolated static func outputTokenPolicy(
    provider: LLMProvider, textCount: Int, thinks: Bool?, translating: Bool = false
  ) -> OutputTokenPolicy {
    switch provider {
    case .ollama:
      // Estimate tokens (~3 chars per token for English), add headroom.
      // For 921-char input: 921/3 + 100 = 407 tokens (~2x actual output of ~195).
      // The pipeline-level timeout (15s) caps runaway generation.
      //
      // #1914: `thinks` is the daemon's OWN answer for this model, taken from
      // the attempt's `/api/tags` facts. It replaces a hand-authored list of
      // four family names, which was a prediction about models other people
      // install and mis-budgeted every thinking model outside it. The model
      // NAME no longer affects this decision at all.
      //
      // A thinking model emits reasoning into `message.thinking`, which still
      // counts against `num_predict` (#272), so it needs the larger floor.
      // Measured 2026-08-01: at deep thinking a 256 cap returned zero content
      // with `done_reason=length`; at 2048 the same request completed. Shallow
      // thinking fits the tight cap comfortably, which is why the first attempt
      // to reproduce that starvation failed — the depth is load-bearing.
      //
      // Non-thinking models keep the tight 256 floor so a rambly generation
      // can't outrun the 15s pipeline timeout. `done_reason=stop` ends
      // generation early for short transcripts.
      //
      // Note the floor only binds on SHORT dictations: above ~5,844 characters
      // `textCount / 3 + 100` already exceeds 2048 and dominates.
      // ONLY a REPORTED not-thinking earns the tight floor. `nil` means the
      // daemon did not report capabilities, and that case takes the larger
      // floor so it reproduces pre-#1914 `main` for the four families the
      // retired prefix list covered, instead of silently downgrading them
      // (PR #1949 cloud review). See `OllamaModelFacts.thinks`.
      let floor =
        thinks == false
        ? LLMConstants.ollamaMaxTokens
        : LLMConstants.ollamaThinkingMaxTokens
      // #5005: a translation is budgeted by the SOURCE, not by the reply, and a reply in
      // another script can need more tokens than the source has characters (English into
      // Japanese, Korean into English). The `count/3` estimate assumes same-language Latin
      // output, so it cut long translations off and the truncation check delivered the
      // source instead. Two tokens per source character gives that headroom; only hosted
      // Ollama models translate, and the pipeline timeout still bounds wall-clock.
      let scaled = translating ? textCount * 2 : textCount / 3 + 100
      return .capped(max(scaled, floor))
    case .egOne:
      // #1271: character-count cap, CJK-safe shape (Codex r14) — the
      // Ollama-style `count/3` estimate assumes spaced Latin text and
      // under-budgets unsegmented scripts (a 3,000-char Japanese dictation
      // needs ~3,000 output tokens, not ~1,100), letting llama-server stop
      // at the cap and paste a TRUNCATED polish. Latin gets ~4x headroom;
      // the tight 256 floor stays (fixed-prompt instruct tune, no thinking
      // tokens) and the 15 s budget bounds wall-clock.
      return .capped(max(textCount, LLMConstants.ollamaMaxTokens))
    case .s1Mini:
      // #2649: same CJK-safe character-count shape as EG-1 above, and the same
      // hazard it exists to avoid — a `count/3` estimate under-budgets
      // unsegmented scripts, the server stops at the cap, and the connector is
      // handed a TRUNCATED polish. Measured on this model: an input that fits
      // can still exhaust the window during generation and come back HTTP 200
      // with `finish_reason: length`, so the cap is one of two defences and the
      // connector's length check is the other.
      return .capped(max(textCount, LLMConstants.ollamaMaxTokens))
    case .claude:
      // The Anthropic API requires `max_tokens`; fixed generous value.
      return .capped(LLMConstants.claudeMaxOutputTokens)
    case .openAI, .gemini, .appleIntelligence, .egM, .none:
      // Apple Intelligence ignores the field (computes its own budget).
      return .providerDefault
    }
  }

  /// Shape-only receipt of the resolved thinking value for the debug log
  /// (#1770). Names the dialect as well as the value, since sending the wrong
  /// KEY is the failure this line exists to make visible. No user content.
  private static func thinkingReceipt(_ thinking: ResolvedThinking?) -> String {
    switch thinking {
    case .none: return "none"
    case .budget(let v): return "budget=\(v)"
    case .level(let v): return "level=\(v)"
    case .effort(let v): return "effort=\(v)"
    }
  }

  /// #1914: Ollama's thinking value, resolved from the attempt's observed facts.
  ///
  /// A thinking model gets an explicit `"low"`, never an omitted field and never
  /// a boolean. Omission means the model's DEFAULT depth, which is what produced
  /// the empty output in ENVIOUSWISPR-4M; `"low"` addresses the cause while the
  /// enlarged budget accommodates what remains. Measured 2026-08-01: `"low"` was
  /// ~3x faster than `"high"` at identical output length.
  ///
  /// `think: false` is FORBIDDEN and this is confirmed on three models —
  /// `gpt-oss:120b-cloud` and `gemma4:latest` both ignored it and emitted
  /// reasoning anyway, while `nemotron-3-super:cloud` honoured it. A value two of
  /// three models silently ignore cannot be a control, so a non-thinking model
  /// sends no field at all rather than an explicit false.
  ///
  /// Three-state. Readiness always resolves before a polish attempt, so a
  /// missing ANSWER is impossible here — but a daemon that never reported
  /// `capabilities` leaves the FACT unknown, and `nil` says so.
  ///
  /// Only a reported `true` sends a thinking level. Unknown sends no `think`
  /// key, exactly as pre-#1914 `main` did for every model, so a daemon without
  /// the undocumented field cannot receive a dialect it may not understand.
  private static func ollamaThinking(thinks: Bool?) -> ResolvedThinking? {
    .ollama(thinks: thinks)
  }

  /// Carry the per-model capability value onto the wire (#1770; #1831 removed
  /// the user toggle that used to pick between a fast and a deep value).
  ///
  /// This function knows NO model ids. Providers disagree on both the wire key
  /// and the legal values per model — Gemini 2.5 wants an integer budget,
  /// Gemini 3 wants a string level and rejects budget 0 — and encoding that
  /// here is what shipped `thinkingBudget: 0` to models that refuse it. The
  /// dialect and its value live together in
  /// `LLMModelCapabilities.thinkingControl`; this only changes the type.
  ///
  /// Static and fed from `process()`'s entry snapshot, never from `self`, so a
  /// concurrent settings change cannot tear it away from the model the rest of
  /// the request was built for.
  private static func resolveThinking(
    control: LLMModelCapabilities.ThinkingControl
  ) -> ResolvedThinking? {
    control.resolved
  }
}
