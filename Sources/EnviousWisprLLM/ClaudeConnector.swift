import EnviousWisprCore
import Foundation

/// Anthropic Claude Messages API connector for transcript polishing.
///
/// We never ask Claude to think (`LLMModelCapabilities.thinkingControl` is
/// `.unsupported` for every Claude model); we ask it to think as little as the
/// model allows, and the thinking part of the body is per model
/// (`LLMModelCapabilities.claudeRequestShape`, #3425). `temperature`/`top_p`/
/// `top_k` are omitted from the request body — Claude generations released
/// after Opus 4.6 reject a non-default `temperature`, including 0, with an HTTP
/// 400; omitting them unconditionally is the same shape #1330 established for
/// OpenAI's reasoning family, applied here so a future catalog model doesn't
/// silently break. `thinking` is the one sampling-adjacent field that IS sent
/// (GitHub cloud review P2, PR #1712) — several current models
/// (`claude-sonnet-5`, `claude-opus-4-8`, `claude-opus-4-7`) default to
/// Anthropic's "adaptive" thinking mode when `thinking` is omitted entirely,
/// which would spend thinking tokens and could push a polish call past its
/// latency budget. Most models take `{"type":"disabled"}`; Sonnet 5.5 takes
/// `{"type":"between_tools"}` instead; Opus 5.5 cannot switch thinking off at
/// all, so it gets `output_config.effort: "low"` and its `thinking` blocks are
/// dropped by `extractResponseText`. No streaming
/// (`onToken` accepted but unused, matching OpenAI's precedent) and no
/// unsupported-param strip-and-retry: an id whose shape we got wrong gets an
/// HTTP 400, which the picker probe turns into "not offered".
public struct ClaudeConnector: TranscriptPolisher {
  /// Transport seam (#4353 PR 5): one physical batch HTTP exchange, as `OpenAIConnector`
  /// has. The weekly cloud model routine and scripted tests inject it; production always
  /// uses the shared session.
  typealias RequestExecutor = @Sendable (
    URLRequest,
    LLMTaskMetricsCollector
  ) async throws -> (Data, URLResponse)

  private let keychainManager: KeychainManager
  private let requestExecutor: RequestExecutor
  /// #4353 D6: the cloud model list the operation that built this connector captured.
  private let cloudModelList: CloudModelList?
  private let baseURL = "https://api.anthropic.com/v1/messages"
  private static let apiVersion = "2023-06-01"

  public init(keychainManager: KeychainManager = KeychainManager(), cloudModelList: CloudModelList?) {
    self.keychainManager = keychainManager
    self.cloudModelList = cloudModelList
    self.requestExecutor = { request, collector in
      try await LLMNetworkSession.shared.session.data(for: request, delegate: collector)
    }
  }

  /// Test seam. Production callers use the public init.
  init(
    keychainManager: KeychainManager, cloudModelList: CloudModelList?,
    requestExecutor: @escaping RequestExecutor
  ) {
    self.keychainManager = keychainManager
    self.cloudModelList = cloudModelList
    self.requestExecutor = requestExecutor
  }

  public func polish(
    text: String,
    instructions: PolishInstructions,
    config: LLMProviderConfig,
    onToken: (@Sendable (String) -> Void)?
  ) async throws -> LLMResult {
    let apiKey = try getAPIKey(config: config)

    guard let url = URL(string: baseURL) else {
      throw LLMError.requestFailed("Invalid Claude URL")
    }
    // #1710: the Anthropic API REQUIRES `max_tokens`. `.capped` carries the
    // policy value; an unexpected `.providerDefault` maps defensively to the
    // fixed constant (non-crashing invariant guard, not a second authority).
    let resolved = Self.resolvedMaxTokens(config.outputTokens)
    let maxTokens = resolved.value
    if resolved.usedFallback {
      Task {
        await AppLogger.shared.log(
          "Claude received providerDefault output-token policy; "
            + "using required fallback \(maxTokens)",
          level: .info, category: "LLM"
        )
      }
    }
    let body = Self.makeRequestBody(
      model: config.model,
      list: cloudModelList,
      maxTokens: maxTokens,
      system: instructions.systemPrompt,
      userText: text
    )
    // #3425: the pipeline's `thinking=` receipt describes `ResolvedThinking`,
    // which is nil for Claude whatever the body says, so the shape the body
    // actually carries is logged here. Content-free: ids and numbers only.
    let shape = LLMProvider.claude.modelCapabilities(model: config.model, list: cloudModelList)
      .claudeRequestShape
    Task {
      await AppLogger.shared.log(
        "Claude request shape: model=\(config.model) shape=\(shape) max_tokens=\(maxTokens)",
        level: .info, category: "LLM"
      )
    }

    let request = try Self.makeHTTPRequest(url: url, apiKey: apiKey, body: body)

    // Allocate the call number once per logical polish. Retries reuse the
    // same number so logs never mistake a retried polish for multiple
    // independent calls (mirrors GeminiConnector/OpenAIConnector).
    let callNumber = LLMNetworkSession.shared.nextCallNumber()

    // #5393: Faster polish. One fast-lane send first; on any miss the standard request above
    // answers, under the same call number. Claude's standard lane needs no field: an omitted
    // `speed` is standard.
    guard let fast = config.fastAttempt else {
      return try await performWithRetry(config: config) {
        try await self.polishBatch(request: request, config: config, callNumber: callNumber)
      }
    }
    let outcome: FastPolishOutcome
    var detail: String?
    if FastModeRefusals.contains(.claude, model: config.model) {
      outcome = .refused
    } else {
      let fastRequest = try Self.makeHTTPRequest(
        url: url, apiKey: apiKey,
        body: Self.makeRequestBody(
          model: config.model, list: cloudModelList, maxTokens: maxTokens,
          system: instructions.systemPrompt, userText: text, fast: true))
      let send: @Sendable () async throws -> FastSendResult = { [self] in
        try await fastSend(request: fastRequest, config: config, callNumber: callNumber)
      }
      switch try await FastAttemptRunner.run(budgetSeconds: fast.budgetSeconds, send: send) {
      case .success(let answer):
        let served: FastPolishOutcome = answer.served ? .served : .notServed
        FastAttemptRunner.log(provider: "claude", model: config.model, outcome: served, detail: nil)
        return answer.0.with(fastPolish: served)
      case .failure(.refused):
        FastModeRefusals.record(.claude, model: config.model)
        outcome = .refused
      case .failure(.notServed(let why)):
        outcome = .notServed
        detail = why
      }
    }
    FastAttemptRunner.log(provider: "claude", model: config.model, outcome: outcome, detail: detail)
    let result = try await performWithRetry(config: config) {
      try await self.polishBatch(request: request, config: config, callNumber: callNumber)
    }
    return result.with(fastPolish: outcome)
  }

  private static func makeHTTPRequest(
    url: URL, apiKey: String, body: [String: Any]
  ) throws -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
    request.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
    request.setValue("application/json", forHTTPHeaderField: "content-type")
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    // #2635: no per-request timeout. `LLMNetworkSession`'s configuration owns
    // the idle ceiling for every request on the shared session, and a
    // per-request value would SHADOW it (measured; see that file).
    return request
  }

  /// #5393: the weekly cloud model routine's fast probe: the same one send a Faster polish
  /// makes first, with no fallback.
  func fastProbe(envelope: PromptEnvelope, config: LLMProviderConfig) async throws -> FastSendResult {
    let apiKey = try getAPIKey(config: config)
    guard let pair = envelope.asSingleTurn(), let url = URL(string: baseURL) else {
      throw LLMError.requestFailed("Claude fast probe needs a single-turn prompt envelope")
    }
    let request = try Self.makeHTTPRequest(
      url: url, apiKey: apiKey,
      body: Self.makeRequestBody(
        model: config.model, list: cloudModelList,
        maxTokens: Self.resolvedMaxTokens(config.outputTokens).value, system: pair.system,
        userText: pair.user, fast: true))
    return try await fastSend(
      request: request, config: config, callNumber: LLMNetworkSession.shared.nextCallNumber())
  }

  /// #5393: one fast-lane send. No retries: a failure is the caller's cue to send the
  /// standard request. Shared with the weekly cloud model routine.
  func fastSend(
    request: URLRequest, config: LLMProviderConfig, callNumber: Int
  ) async throws -> FastSendResult {
    let collector = LLMTaskMetricsCollector()
    var statusForLog = "fast_pending"
    defer {
      let line = LLMTaskMetricsCollector.format(
        provider: "claude", model: config.model, callNumber: callNumber,
        status: statusForLog, metrics: collector.metrics)
      Task { await AppLogger.shared.log(line, level: .info, category: "LLM") }
    }
    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await requestExecutor(request, collector)
    } catch {
      statusForLog = "fast_error:\(Self.shortError(error))"
      throw error
    }
    guard let http = response as? HTTPURLResponse else {
      statusForLog = "fast_error:non_http_response"
      throw LLMError.requestFailed("Invalid response")
    }
    statusForLog = "fast_\(http.statusCode)"
    guard http.statusCode == 200 else {
      let body = String(data: data, encoding: .utf8) ?? ""
      if http.statusCode == 400, Self.isFastLaneRefusal(errorBody: body) { return .refused }
      throw LLMError.classified(Self.classify(statusCode: http.statusCode, bodyString: body))
    }
    do {
      let extracted = try Self.extractResponseText(from: data)
      try Self.rejectTruncationIfNeeded(truncated: extracted.truncated, config: config)
      return .answered(
        LLMResult(polishedText: extracted.text.trimmingCharacters(in: .whitespacesAndNewlines)),
        served: Self.responseSpeed(from: data) == Self.fastSpeed)
    } catch {
      statusForLog = "fast_error_after_200:\(Self.shortError(error))"
      throw error
    }
  }

  /// #5393: Anthropic's request and `usage.speed` value for its fast lane.
  static let fastSpeed = "fast"

  /// #5393: `usage.speed` of a 200 answer, nil when absent.
  static func responseSpeed(from data: Data) -> String? {
    let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    return (json?["usage"] as? [String: Any])?["speed"] as? String
  }

  /// #5393: Anthropic's refusal of the fast lane for a model: HTTP 400
  /// `invalid_request_error` whose message names the `speed` parameter (live, 2026-12-14:
  /// "'<id>' does not support the `speed` parameter."). Any other 400 is not a refusal.
  static func isFastLaneRefusal(errorBody: String) -> Bool {
    guard let data = errorBody.data(using: .utf8),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let error = json["error"] as? [String: Any],
      error["type"] as? String == "invalid_request_error",
      let message = error["message"] as? String
    else { return false }
    return message.contains("`speed`")
  }

  public func polish(
    envelope: PromptEnvelope,
    config: LLMProviderConfig,
    onToken: (@Sendable (String) -> Void)?
  ) async throws -> LLMResult {
    // The `.cloudFixed` family Claude joins always produces exactly one
    // system and one user message, so this should never be reached — but
    // the connector fails loud rather than silently dropping content if a
    // future prompt path ever hands it a few-shot or multi-turn envelope.
    guard let pair = envelope.asSingleTurn() else {
      throw LLMError.requestFailed("Claude requires a single-turn prompt envelope")
    }
    return try await polish(
      text: pair.user,
      instructions: PolishInstructions(systemPrompt: pair.system ?? ""),
      config: config,
      onToken: onToken
    )
  }

  // MARK: - Truncation rejection (#1710)

  /// A max_tokens stop is a PARTIAL rewrite — reject whole; the pipeline
  /// keeps the complete pre-polish text. The production decision seam:
  /// `polish` feeds `extractResponseText`'s truncated flag here, and tests
  /// drive the same function.
  static func rejectTruncationIfNeeded(truncated: Bool, config: LLMProviderConfig) throws {
    guard truncated else { return }
    Task {
      await AppLogger.shared.log(
        "WARNING: Claude response truncated; rejecting partial output "
          + "(stop_reason=max_tokens, model=\(config.model), policy=\(config.outputTokens))",
        level: .info, category: "LLM"
      )
    }
    throw LLMError.classified(.outputTruncated)
  }

  // MARK: - Request construction

  /// Resolve the required `max_tokens` value for a policy (#1710). Static
  /// and pure for fixture testing. `usedFallback` marks the defensive
  /// `.providerDefault` mapping so the call site can log the invariant breach.
  static func resolvedMaxTokens(
    _ policy: OutputTokenPolicy
  ) -> (value: Int, usedFallback: Bool) {
    switch policy {
    case .capped(let value): return (value, false)
    case .providerDefault: return (LLMConstants.claudeMaxOutputTokens, true)
    }
  }

  /// The single owner of the Claude request shape, used by both production
  /// polish and `LLMModelDiscovery.probeClaude` — so a probe/production body
  /// mismatch can never report a model "available" against a shape
  /// production doesn't actually send. `system` is omitted entirely when
  /// nil/empty (the probe passes `nil`; production always has a real system
  /// prompt for the `.cloudFixed` family). Deliberately module-internal
  /// (not `private`): `LLMModelDiscovery` calls this from another file in
  /// the same `EnviousWisprLLM` module.
  static func makeRequestBody(
    model: String,
    list: CloudModelList?,
    maxTokens: Int,
    system: String?,
    userText: String,
    fast: Bool = false
  ) -> [String: Any] {
    // Which thinking field a model accepts is a per-model API quirk, not
    // something the catalog's declared capability shape predicts (GitHub cloud
    // review r2, PR #1712: `claude-fable-5` rejected `disabled` while sharing
    // `claude-sonnet-5`'s catalog shape). The decision therefore lives in
    // `LLMModelCapabilities.claudeRequestShape`, keyed on exact ids (the caller's captured
    // cloud model list, #4353 D6) and verified live (#3425); an id whose shape is wrong still falls through the generic
    // non-200 path in `probeClaude` (not offered) and `classify` (`.badRequest`).
    var body: [String: Any] = [
      "model": model,
      "max_tokens": maxTokens,
      "messages": [["role": "user", "content": userText]],
    ]
    switch LLMProvider.claude.modelCapabilities(model: model, list: list).claudeRequestShape {
    case .thinkingDisabled:
      body["thinking"] = ["type": "disabled"]
    case .thinkingBetweenTools:
      body["thinking"] = ["type": "between_tools"]
    case .effortLow:
      body["output_config"] = ["effort": "low"]
    }
    if let system, !system.isEmpty {
      body["system"] = system
    }
    // #5393: Faster polish only. Absent means standard speed.
    if fast {
      body["speed"] = fastSpeed
    }
    return body
  }

  // MARK: - Batch

  private func polishBatch(
    request: URLRequest,
    config: LLMProviderConfig,
    callNumber: Int
  ) async throws -> LLMResult {
    let collector = LLMTaskMetricsCollector()
    var statusForLog = "pending"
    defer {
      let line = LLMTaskMetricsCollector.format(
        provider: "claude", model: config.model, callNumber: callNumber,
        status: statusForLog, metrics: collector.metrics
      )
      Task { await AppLogger.shared.log(line, level: .info, category: "LLM") }
    }

    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await requestExecutor(request, collector)
    } catch {
      statusForLog = "error:\(Self.shortError(error))"
      throw error
    }

    guard let httpResponse = response as? HTTPURLResponse else {
      statusForLog = "error:non_http_response"
      throw LLMError.requestFailed("Invalid response")
    }
    statusForLog = String(httpResponse.statusCode)

    // Post-header failures (non-200 body, malformed JSON, no text blocks,
    // all-empty text) must be reflected in statusForLog so the defer never
    // records a successful-looking line for a failed call. A genuinely
    // malformed (non-JSON) body propagates as a raw JSONSerialization decode
    // error here, matching GeminiConnector/OpenAIConnector's existing
    // precedent rather than inventing a bespoke rewrite to `.emptyResponse`.
    let responseText: String
    do {
      if httpResponse.statusCode != 200 {
        let body = String(data: data, encoding: .utf8) ?? ""
        try handleHTTPError(statusCode: httpResponse.statusCode, body: body)
      }

      let extracted = try Self.extractResponseText(from: data)
      responseText = extracted.text
      // #1710: the throw happens inside this do block so the catch below
      // stamps error_after_<code>; the decision itself is the production
      // seam tests drive directly.
      try Self.rejectTruncationIfNeeded(truncated: extracted.truncated, config: config)
    } catch {
      statusForLog = "error_after_\(httpResponse.statusCode):\(Self.shortError(error))"
      throw error
    }

    return LLMResult(
      polishedText: responseText.trimmingCharacters(in: .whitespacesAndNewlines)
    )
  }

  // MARK: - Shared

  private func handleHTTPError(statusCode: Int, body: String) throws -> Never {
    #if DEBUG
      let truncated = String(body.prefix(200))
      Task {
        await AppLogger.shared.log(
          "Claude HTTP \(statusCode): \(truncated)",
          level: .verbose, category: "LLM"
        )
      }
    #else
      Task {
        await AppLogger.shared.log(
          "Claude HTTP \(statusCode)",
          level: .verbose, category: "LLM"
        )
      }
    #endif
    throw LLMError.classified(Self.classify(statusCode: statusCode, bodyString: body))
  }

  /// Pure status+body -> reason classifier (#945). Anthropic's `rate_limit_error`
  /// type is a clean signal (unlike Gemini's ambiguous `RESOURCE_EXHAUSTED`), so
  /// 429 maps directly to `.rateLimited`, no `.rateLimitedOrQuota` needed. The
  /// low-credit-balance body shape is unverified (JUDGMENT-CALL, plan §2.5): a
  /// best-effort substring match on a 400 body, falling through to the generic
  /// `.badRequest` otherwise. Unit-testable without network mocking.
  static func classify(statusCode: Int, bodyString: String) -> PolishFailureReason {
    switch statusCode {
    case 400:
      if bodyString.contains("credit balance") { return .outOfCredits }
      // Real observed body (2026-07-20, live 250k-token overrun against the
      // founder's account): {"type":"error","error":{"type":"invalid_request_error",
      // "message":"prompt is too long: 250024 tokens > 200000 maximum"}} — matches
      // OpenAI/Gemini's existing `.inputTooLong` classification for the same
      // real-world failure (Codex r7), not left as a generic `.badRequest`
      // that would misread a too-long dictation as a configuration defect.
      if bodyString.contains("prompt is too long") { return .inputTooLong }
      return .badRequest
    case 401:
      return .apiKeyRejected
    case 402:
      // Documented, not guessed (GitHub cloud review r3, PR #1712,
      // confirmed against https://platform.claude.com/docs/en/api/errors):
      // 402 is Anthropic's dedicated `billing_error` status for a billing
      // or payment problem (e.g. no prepaid credits) — the same real-world
      // condition `.outOfCredits` already exists to name, not a generic
      // client-error/configuration-problem case.
      return .outOfCredits
    case 403:
      return .accessDenied
    case 404:
      return .modelUnavailable
    case 413:
      // Documented, not guessed (GitHub cloud review r4, PR #1712,
      // confirmed against the same
      // https://platform.claude.com/docs/en/api/errors fetch that
      // established 402 above): 413 is Anthropic's dedicated
      // `request_too_large` status for a request exceeding the Messages
      // API's byte-size limit — the same real-world "your dictation is
      // too long for this request" condition `.inputTooLong` already
      // names for the 400 prompt-is-too-long case above, just hit via a
      // different limit (byte size vs. token count).
      return .inputTooLong
    case 429:
      return .rateLimited
    case 500...599:
      return .providerServerError
    default:
      return (400...499).contains(statusCode) ? .badRequest : .unknown
    }
  }

  /// Pure success-body parser (#158, Codex r6). Extracts and validates the
  /// text content of a 200 Claude response, and reports whether Anthropic
  /// truncated it (`stop_reason == "max_tokens"`). Unit-testable without
  /// network mocking, mirroring `makeRequestBody`/`classify`'s pattern.
  ///
  /// Emptiness is checked on the TRIMMED text, not the raw joined text: a
  /// whitespace/newline-only response has a non-empty raw string but is a
  /// successful-looking empty result once `polishBatch` trims it into the
  /// final `LLMResult` — checking the untrimmed value here would let that
  /// case through as a false "success" and hide a real provider failure
  /// from the pipeline's fallback logic.
  static func extractResponseText(from data: Data) throws -> (text: String, truncated: Bool) {
    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    guard let content = json?["content"] as? [[String: Any]] else {
      throw LLMError.emptyResponse
    }
    let text =
      content
      .filter { $0["type"] as? String == "text" }
      .compactMap { $0["text"] as? String }
      .joined()
    let truncated = (json?["stop_reason"] as? String) == "max_tokens"
    // `stop_reason: "refusal"` is a documented Anthropic value for a model declining to
    // continue. It is checked BEFORE the empty-content guard (#3425, Codex build r1): Anthropic
    // documents refusals that arrive with `content: []`, and the guard below would turn those
    // into `.emptyResponse`, which alerts and is the wrong class. A refusal that still carries
    // explanatory TEXT would otherwise pass every check and be pasted as if it were cleaned-up
    // dictation (Codex r7), so both shapes classify like OpenAI/Gemini's `.contentBlocked`.
    if (json?["stop_reason"] as? String) == "refusal" {
      throw LLMError.classified(.contentBlocked)
    }
    // #1710 cloud review P2 class: empty text that ALSO carries max_tokens
    // is a provider condition — return the truncated flag so the decision
    // seam classifies it as outputTruncated, never our alerting
    // emptyResponse. Empty WITHOUT the marker stays emptyResponse.
    guard truncated || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw LLMError.emptyResponse
    }
    return (text, truncated)
  }

  /// Short error token for diagnostic log lines. Mirrors
  /// GeminiConnector.shortError/OpenAIConnector.shortError.
  fileprivate static func shortError(_ error: Error) -> String {
    if let urlError = error as? URLError {
      return "urlerror_\(urlError.code.rawValue)"
    }
    if error is CancellationError {
      return "cancelled"
    }
    return "\(type(of: error))"
  }

  // MARK: - Retry

  private func performWithRetry(
    config: LLMProviderConfig,
    maxRetries defaultRetries: Int = LLMRetryPolicy.defaultMaxRetries,
    delays: [UInt64] = LLMRetryPolicy.defaultDelays,
    operation: () async throws -> LLMResult
  ) async throws -> LLMResult {
    var lastError: Error?
    // #2641: what this attempt waited, so its outcome row can say so.
    var sleptBeforeAttempt: UInt64 = 0
    // #3972: a caller that owns its own retries (the meeting summary) sets
    // `config.maxRetries`; nil keeps the default every polish uses.
    let maxRetries = config.maxRetries ?? defaultRetries
    for attempt in 0...maxRetries {
      if attempt > 0 {
        let delay = delays[min(attempt - 1, delays.count - 1)]
        sleptBeforeAttempt = delay
        Task {
          await AppLogger.shared.log(
            "Claude retry \(attempt)/\(maxRetries) after \(delay / 1_000_000)ms (model=\(config.model))",
            level: .verbose, category: "LLM"
          )
        }
        try await Task.sleep(nanoseconds: delay)
      }
      do {
        let result = try await operation()
        // #2641: a retry that RECOVERED is the row nothing else records.
        if attempt > 0 {
          LLMRetryPolicy.reportRetry(
            keychainManager.telemetrySink, provider: .claude, retrying: lastError,
            attempt: attempt, delayNanoseconds: sleptBeforeAttempt, succeeded: true)
        }
        return result
      } catch {
        if attempt > 0 {
          LLMRetryPolicy.reportRetry(
            keychainManager.telemetrySink, provider: .claude, retrying: lastError,
            attempt: attempt, delayNanoseconds: sleptBeforeAttempt, succeeded: false)
        }
        lastError = error
        if !LLMRetryPolicy.isRetryable(error) { throw error }
      }
    }
    throw lastError ?? LLMError.requestFailed("All retries exhausted")
  }

  private func getAPIKey(config: LLMProviderConfig) throws -> String {
    guard let keychainId = config.apiKeyKeychainId else {
      throw LLMError.classified(.apiKeyMissing)
    }
    do {
      return try keychainManager.retrieve(key: keychainId)
    } catch KeyStoreError.retrieveFailed(let status) where status == errSecItemNotFound {
      // No key is stored. NOTE this is the arm a real no-key user takes, not the
      // `guard` above: `LLMPolishStep` always supplies the fixed key id for a cloud
      // provider, so `apiKeyKeychainId` is never nil in production. Classify
      // by what the STORE says, not by whether an id was passed.
      throw LLMError.classified(.apiKeyMissing)
    } catch {
      // A key IS stored but could not be read (corrupt entry, locked Keychain,
      // missing entitlement, migration bug). The user sees the same notice as the
      // no-key case — re-entering the key in Settings fixes both — but this one is
      // OUR defect and keeps its own alerting fingerprint.
      throw LLMError.classified(.apiKeyUnreadable)
    }
  }
}
