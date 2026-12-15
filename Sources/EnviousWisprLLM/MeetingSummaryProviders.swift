import EnviousWisprCore
import Foundation

#if canImport(FoundationModels)
  import FoundationModels
#endif

/// The model call behind each summary-capable provider and model (#3972 R44), with the window
/// it runs in and where it runs. Hosted providers and Ollama go through their own connectors
/// with the summary's envelope (they send system and user as given), with connector retries off
/// (`MeetingSummary` owns them), the same thinking resolution polish uses, and an output cap
/// equal to the reserve the plan keeps. Apple Intelligence gets a session of its own with the
/// summary's instructions, because its connector builds the dictation recipe and ignores custom
/// instructions. S1-mini is a cleanup model and has no summary call, under its own provider or
/// through Ollama. Native EG-1 writes summaries (#4319), but on the bundled server the app lends
/// to the attempt, which this enum cannot reach: the AppKit wiring prepares EG-1 itself
/// (`EGOneSummaryEngine`) and `prepare` refuses it here as a defensive default.
///
/// An answer cut short is never accepted: the hosted connectors reject a length stop
/// themselves, Ollama's is refused here (`LLMResult.stoppedEarly`), and Apple Intelligence runs
/// without a response cap (a cap there truncates silently), so an answer that outgrows its
/// window is the framework's reported overflow.
public enum MeetingSummaryProviders {
  /// A summary-capable model, ready to call.
  public struct Prepared: Sendable {
    public let execution: MeetingSummary.Execution
    public let window: MeetingSummary.Window
    public let complete: MeetingSummary.Complete
    /// #4319: runs once when the attempt that prepared this ends, however it ends, so an engine
    /// lent to the attempt is given back. A no-op for every provider that borrows nothing.
    public let finish: @Sendable () async -> Void
    /// #4319: runs after each local lane admission, before the call. EG-1 takes the shared
    /// server here on the first call; nil for every provider that borrows nothing.
    public let borrow: (@Sendable () async throws -> BorrowOutcome)?
    /// #4473: the revision of the weights this attempt was prepared for (for EG-1 it names the
    /// size too), captured with the attempt. The attempt's saved configuration identity uses
    /// this, not a later reading of Settings. nil for a provider with no local artifact.
    public let artifactRevision: String?
    /// Optional hook allowing `MeetingSummaryOwner` to attach a progress callback per attempt.
    public let registerProgress:
      (@Sendable (@escaping @Sendable (SummaryWriteProgress) -> Void) -> Void)?

    public init(
      execution: MeetingSummary.Execution, window: MeetingSummary.Window,
      complete: @escaping MeetingSummary.Complete,
      finish: @escaping @Sendable () async -> Void = {},
      borrow: (@Sendable () async throws -> BorrowOutcome)? = nil,
      artifactRevision: String? = nil,
      registerProgress: (@Sendable (@escaping @Sendable (SummaryWriteProgress) -> Void) -> Void)? =
        nil
    ) {
      self.artifactRevision = artifactRevision
      self.execution = execution
      self.window = window
      self.complete = complete
      self.finish = finish
      self.borrow = borrow
      self.registerProgress = registerProgress
    }
  }

  /// What borrowing the engine for a call found (#4319).
  public enum BorrowOutcome: Sendable, Equatable {
    /// The engine is this attempt's; make the call.
    case ready
    /// Something else holds it (a file import): give the lane back and wait for a local turn.
    case retryLater
  }

  /// Why no summary can be written now.
  public enum Unavailable: Error, Equatable {
    case noProvider
    case notForSummaries
    /// Ollama is not running or lacks the model, or Apple Intelligence is not available.
    case notReady
    /// The Ollama app is older than 0.12.6, which cannot be asked to report a prompt that does
    /// not fit instead of cutting it.
    case ollamaTooOld
    /// #4353 D9: OpenAI, Gemini or Claude with no model chosen. Found before any key read,
    /// planning or connector, so no request is sent; the caller knows which provider it asked.
    case noModelChosen
  }

  /// The window Ollama runs a summary call with, sent as `num_ctx` with `truncate` and `shift`
  /// off, so the daemon reports a prompt or answer that does not fit. Polish sends none of these
  /// and keeps the daemon's default window, which silently drops the start of a longer prompt.
  static let ollamaContextTokens = 8_192

  /// Planning windows for hosted models, which publish no window in their APIs. Each named
  /// family's smallest published window is at least 128,000 tokens (Gemini 1.5 and later:
  /// 1,048,576; Claude 3 and later: 200,000; OpenAI GPT-4o, GPT-4.5 and o1-mini: 128,000;
  /// GPT-4.1: 1,047,576; GPT-5: 400,000; o1, o3, o4-mini: 200,000). Any other model the picker
  /// can list (the original GPT-4, GPT-3.5, Gemini 1.0) is planned at 8,000, the smallest of
  /// those, so an unknown model is planned small rather than overflowed. A plan that does not
  /// fit is refused before any call (`Failure.windowTooSmall`); a model whose real window is
  /// smaller still reports the overflow, and the summary re-plans with the byte count.
  static func hostedContextTokens(_ provider: LLMProvider, model: String) -> Int {
    let id = model.lowercased()
    switch provider {
    case .gemini:
      let old = id.hasPrefix("gemini-1.0") || id == "gemini-pro"
      return id.hasPrefix("gemini-") && !old ? 128_000 : 8_000
    case .claude:
      return id.hasPrefix("claude-") && !id.hasPrefix("claude-2") && !id.hasPrefix("claude-instant")
        ? 128_000 : 8_000
    case .openAI:
      let large = ["gpt-4o", "gpt-4.1", "gpt-4.5", "gpt-5", "gpt-6", "o1", "o3", "o4"]
      return large.contains { id.hasPrefix($0) } ? 128_000 : 8_000
    case .ollama, .appleIntelligence, .egOne, .egM, .s1Mini, .none:
      return 0
    }
  }

  /// Output room for a model that may think before it writes, on top of the visible answer:
  /// reasoning counts against the output cap on OpenAI and Gemini, and against `num_predict` on
  /// Ollama.
  static let thinkingReserveTokens = 8_000

  /// The output cap, sent and reserved, for a hosted model: the visible answer, plus thinking
  /// room where the model may think (an OpenAI reasoning model, any Gemini model, since Gemini
  /// 2.5 and later think by default), or Claude's polish ceiling, which its connector's own
  /// thinking part fits inside.
  static func hostedOutputTokens(
    _ provider: LLMProvider, model: String, list: CloudModelList?
  ) -> Int {
    let capabilities = provider.modelCapabilities(model: model, list: list)
    switch provider {
    case .openAI:
      // #4353 D6: keyed on the resolved thinking control, never on temperature, so a list
      // edit to temperature alone cannot change the summary's output cap. For every seed
      // OpenAI row the two agree (an effort is sent exactly when temperature is omitted).
      return capabilities.thinkingControl != .unsupported
        ? MeetingSummary.outputTokens + thinkingReserveTokens : MeetingSummary.outputTokens
    case .gemini: return MeetingSummary.outputTokens + thinkingReserveTokens
    case .claude: return LLMConstants.claudeMaxOutputTokens
    case .ollama, .appleIntelligence, .egOne, .egM, .s1Mini, .none: return 0
    }
  }

  /// A hosted summary request: the output cap equal to the reserve, connector retries off, and
  /// the thinking value polish would send (Claude's thinking part comes from its connector,
  /// `claudeRequestShape`).
  static func hostedConfig(
    _ provider: LLMProvider, model: String, keyID: String, list: CloudModelList?,
    openAIAuth: OpenAIAuthMode = .apiKey
  ) -> LLMProviderConfig {
    let thinking =
      provider == .claude
      ? nil : provider.modelCapabilities(model: model, list: list).thinkingControl.resolved
    return LLMProviderConfig(
      model: model,
      apiKeyKeychainId: provider == .openAI && openAIAuth == .chatGPTPlan ? nil : keyID,
      outputTokens: .capped(hostedOutputTokens(provider, model: model, list: list)),
      temperature: 0,
      thinking: thinking, maxRetries: 0, openAIAuth: provider == .openAI ? openAIAuth : .apiKey)
  }

  /// The call for `provider` and `model`, or why there is none. Ollama is asked first for its
  /// own facts about the model (where it runs, whether it thinks), as polish does per attempt,
  /// and for its version: one that cannot be told not to cut a prompt is refused.
  /// `cloudModelList` is the list the summary attempt captured at its start (#4353 D6); the
  /// planning reserve, the request config and the connector all read it.
  public static func prepare(
    provider: LLMProvider, model: String, cloudModelList: CloudModelList?,
    keychain: KeychainManager, openAIAuth: OpenAIAuthMode = .apiKey,
    ollamaReadiness: @Sendable (String) async -> OllamaReadiness = {
      await OllamaConnector().preflightReadiness(model: $0)
    },
    ollamaVersion: @Sendable () async -> String? = { await OllamaConnector().serverVersion() },
    ollamaExecutor: (@Sendable (URLRequest) async throws -> (Data, URLResponse))? = nil
  ) async -> Result<Prepared, Unavailable> {
    // #4353 D9: an empty cloud selection is a setup state, never a request: checked before the
    // capability, the planning window and the connector, so nothing reads the key or calls out.
    if Self.isCloudWithNoModel(provider, model: model) { return .failure(.noModelChosen) }
    switch MeetingSummary.capability(provider, model: model, ollamaModelIsRemote: nil) {
    case .noProvider: return .failure(.noProvider)
    case .notForSummaries: return .failure(.notForSummaries)
    case .supported: break
    }
    switch provider {
    case .openAI, .gemini, .claude:
      let output = hostedOutputTokens(provider, model: model, list: cloudModelList)
      let (keyID, connector): (String, any TranscriptPolisher) =
        switch provider {
        case .openAI:
          (
            KeychainManager.openAIKeyID,
            OpenAIConnector(keychainManager: keychain, cloudModelList: cloudModelList)
          )
        case .gemini: (KeychainManager.geminiKeyID, GeminiConnector(keychainManager: keychain))
        default:
          (
            KeychainManager.claudeKeyID,
            ClaudeConnector(keychainManager: keychain, cloudModelList: cloudModelList)
          )
        }
      let config = hostedConfig(
        provider, model: model, keyID: keyID, list: cloudModelList, openAIAuth: openAIAuth)
      return .success(
        Prepared(
          execution: .hosted,
          window: MeetingSummary.Window(
            contextTokens: hostedContextTokens(provider, model: model),
            outputReserveTokens: output),
          complete: envelope(connector, config)))
    case .ollama:
      guard case .ready(let facts) = await ollamaReadiness(model) else {
        return .failure(.notReady)
      }
      guard OllamaConnector.supportsNoTruncation(version: await ollamaVersion()) else {
        return .failure(.ollamaTooOld)
      }
      guard
        case .supported(let execution) = MeetingSummary.capability(
          .ollama, model: model, ollamaModelIsRemote: facts.isRemote)
      else { return .failure(.notForSummaries) }
      // Only a reported non-thinking model is planned without thinking room; a thinking or
      // unknown one gets polish's thinking floor on top, as polish's own floor rule does.
      let output =
        MeetingSummary.outputTokens
        + (facts.thinks == false ? 0 : LLMConstants.ollamaThinkingMaxTokens)
      let config = LLMProviderConfig(
        model: model, apiKeyKeychainId: nil, outputTokens: .capped(output), temperature: 0,
        thinking: .ollama(thinks: facts.thinks), maxRetries: 0,
        contextTokens: ollamaContextTokens)
      let connector =
        ollamaExecutor.map {
          OllamaConnector(networkExecutor: $0, telemetrySink: keychain.telemetrySink)
        } ?? OllamaConnector(telemetrySink: keychain.telemetrySink)
      return .success(
        Prepared(
          execution: execution,
          window: MeetingSummary.Window(
            contextTokens: ollamaContextTokens, outputReserveTokens: output),
          complete: envelope(connector, config)))
    case .appleIntelligence:
      guard let context = appleContextTokens() else { return .failure(.notReady) }
      return .success(prepareApple(contextTokens: context))
    // EG-1 is prepared by the AppKit wiring, which can lend it the bundled server (#4319);
    // reaching here means a caller skipped that route, so it is refused rather than run against
    // a server nobody reserved.
    case .egOne, .egM, .s1Mini, .none:
      return .failure(.notForSummaries)
    }
  }

  /// #4353 D9: OpenAI, Gemini or Claude with no model chosen (blank counts as none).
  public static func isCloudWithNoModel(_ provider: LLMProvider, model: String) -> Bool {
    switch provider {
    case .openAI, .gemini, .claude:
      return model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .ollama, .appleIntelligence, .egOne, .egM, .s1Mini, .none:
      return false
    }
  }

  /// #5041: Apple Intelligence asks for a bullet count sized to the final call (`.bullets`),
  /// because it restates instead of condensing when combine rounds run.
  static func prepareApple(contextTokens: Int) -> Prepared {
    Prepared(
      execution: .local,
      window: MeetingSummary.Window(
        contextTokens: contextTokens, outputReserveTokens: MeetingSummary.outputTokens,
        listTarget: .bullets, abandonsTimedOutCall: true),
      complete: { instructions, prompt in
        try await apple(instructions: instructions, prompt: prompt)
      })
  }

  /// Apple Intelligence's live context window in tokens, or nil where it is unavailable.
  /// Routes positive sizes and `0` IPC-drop reads through `usableContextWindow(reported:)` (#5027).
  public static func appleContextTokens() -> Int? {
    #if canImport(FoundationModels)
      if #available(macOS 26.0, *) {
        let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
        let isAvailable: Bool
        if case .available = model.availability { isAvailable = true } else { isAvailable = false }
        return appleContextTokens(
          isAvailable: isAvailable, reportedContextSize: { model.contextSize })
      }
    #endif
    return nil
  }

  package static func appleContextTokens(
    isAvailable: Bool, reportedContextSize: () -> Int
  ) -> Int? {
    guard isAvailable else { return nil }
    return AppleIntelligenceConnector.usableContextWindow(reported: reportedContextSize())
  }

  /// The call through a connector. An answer the connector marks as stopped early is refused.
  static func envelope(_ connector: any TranscriptPolisher, _ config: LLMProviderConfig)
    -> MeetingSummary.Complete
  {
    { instructions, prompt in
      let result = try await connector.polish(
        envelope: PromptEnvelope(messages: [
          PromptMessage(role: .system, content: instructions),
          PromptMessage(role: .user, content: prompt),
        ]), config: config, onToken: nil)
      guard !result.stoppedEarly else { throw MeetingSummary.Failure.truncated }
      // The source here is the summary request, not a dictated reply. Preserve
      // the connector's prior added-chatter cleanup at this direct consumer.
      return result.polishedText.strippingLLMPreamble(dictation: prompt)
    }
  }

  private static func apple(instructions: String, prompt: String) async throws -> String {
    #if canImport(FoundationModels)
      if #available(macOS 26.0, *) {
        let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
        guard case .available = model.availability else {
          throw LLMError.frameworkUnavailable("apple_intelligence_unavailable")
        }
        let session = LanguageModelSession(model: model, instructions: instructions)
        try Task.checkCancellation()
        if CancellableDeadlineScope.isAborted { throw TimeoutError(seconds: 0) }
        do {
          // No `maximumResponseTokens`: it truncates the answer without saying so.
          let response = try await session.respond(
            to: prompt, options: GenerationOptions(sampling: .greedy))
          return response.content
        } catch let error where AppleContextOverflow.isOverflow(error) {
          throw MeetingSummary.ContextExceeded()
        }
      }
    #endif
    throw LLMError.frameworkUnavailable("apple_intelligence_unavailable")
  }
}
