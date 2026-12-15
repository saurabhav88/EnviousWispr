import EnviousWisprCore
import Foundation
import os

/// OpenAI Chat Completions API connector for transcript polishing.
///
/// Request shape is per-model (#1330): `LLMModelCapabilities` decides whether
/// `temperature` is serialized, and a bounded unsupported-param
/// strip-and-retry self-heals the static table against provider-side drift
/// (one extra round-trip, memoized per model for the rest of the process).
public struct OpenAIConnector: TranscriptPolisher {
  /// Transport seam: one physical HTTP exchange. Injected by tests to script
  /// reject/succeed sequences; production always uses the shared session.
  typealias RequestExecutor = @Sendable (
    URLRequest,
    LLMTaskMetricsCollector
  ) async throws -> (Data, URLResponse)

  /// #5394: one streamed ChatGPT plan exchange: the HTTP status and the reply's lines, read until
  /// `isLast` answers true. Injected by tests.
  typealias StreamExecutor = @Sendable (
    URLRequest, LLMTaskMetricsCollector, _ isLast: @Sendable (String) -> Bool
  ) async throws -> (status: Int, lines: [String])

  let keychainManager: KeychainManager
  private let requestExecutor: RequestExecutor
  let streamExecutor: StreamExecutor
  let chatGPTSession: ChatGPTSessionStore
  /// #4353 D6: the cloud model list the operation that built this connector captured. Every
  /// request this connector sends, including a strip-and-retry rebuild, reads its policy here.
  private let cloudModelList: CloudModelList?
  private let baseURL = "https://api.openai.com/v1/chat/completions"
  /// #5393: Faster polish only. OpenAI's fast lane answers measurably sooner here than on
  /// Chat Completions (median 0.62-0.66 s against 0.94-1.08 s, gpt-6-luna, 2026-12-14).
  static let responsesURL = "https://api.openai.com/v1/responses"

  /// Params the strip-retry may remove after a qualifying 400. Never
  /// `model`/`messages` — they are the request itself. `max_completion_tokens`
  /// is absent under `.providerDefault` (#1710) and, when present via
  /// `.capped`, is a deliberate policy value the strip must not remove.
  static let strippableParams: Set<String> = ["temperature", "reasoning_effort"]

  /// Process-lifetime memo of params each exact model id rejected, so the
  /// one-round-trip adaptation tax is paid once per model per app run.
  /// Never persisted: an OpenAI-side fix resets on relaunch.
  private static let paramMemo = OSAllocatedUnfairLock<[String: Set<String>]>(initialState: [:])

  public init(keychainManager: KeychainManager = KeychainManager(), cloudModelList: CloudModelList?) {
    self.keychainManager = keychainManager
    self.cloudModelList = cloudModelList
    self.chatGPTSession = .shared
    self.streamExecutor = Self.liveStream
    self.requestExecutor = { request, collector in
      try await LLMNetworkSession.shared.session.data(for: request, delegate: collector)
    }
  }

  /// Test seam. Production callers use the public init.
  init(
    keychainManager: KeychainManager, cloudModelList: CloudModelList?,
    requestExecutor: @escaping RequestExecutor,
    streamExecutor: @escaping StreamExecutor = Self.liveStream,
    chatGPTSession: ChatGPTSessionStore = .shared
  ) {
    self.keychainManager = keychainManager
    self.cloudModelList = cloudModelList
    self.requestExecutor = requestExecutor
    self.streamExecutor = streamExecutor
    self.chatGPTSession = chatGPTSession
  }

  public func polish(
    text: String,
    instructions: PolishInstructions,
    config: LLMProviderConfig,
    onToken: (@Sendable (String) -> Void)?
  ) async throws -> LLMResult {
    // #5394: the plan path never reads the API key, and its Responses endpoint serves models
    // Chat Completions does not.
    if config.openAIAuth == .chatGPTPlan {
      return try await polishOnChatGPTPlan(
        text: text, systemPrompt: instructions.systemPrompt, config: config)
    }

    // Key first: a user must have a usable key before model compatibility
    // becomes the actionable failure (missing/rejected/unreadable-key
    // precedence, #1330 grounded review r4).
    let apiKey = try getAPIKey(config: config)

    // Responses-API-only families (-pro, codex) can never succeed on Chat
    // Completions; fail deterministically with the model-unavailable notice
    // instead of a doomed network call (today only HTTP 404 maps there, and
    // the provider may answer 400 instead).
    let capabilities = LLMProvider.openAI.modelCapabilities(
      model: config.model, list: cloudModelList)
    guard capabilities.supportsChatCompletions else {
      throw LLMError.classified(.modelUnavailable)
    }

    let messages: [[String: String]] = [
      ["role": "system", "content": instructions.systemPrompt],
      ["role": "user", "content": text],
    ]

    // #5393: Faster polish. One fast-lane send first; on any miss the standard request below
    // answers, under the same call number.
    guard let fast = config.fastAttempt else {
      return try await performWithRetry(apiKey: apiKey, messages: messages, config: config)
    }
    let callNumber = LLMNetworkSession.shared.nextCallNumber()
    let outcome: FastPolishOutcome
    var detail: String?
    if FastModeRefusals.contains(.openAI, model: config.model) {
      outcome = .refused
    } else {
      let send: @Sendable () async throws -> FastSendResult = { [self] in
        try await fastSend(
          apiKey: apiKey, messages: messages, config: config, callNumber: callNumber)
      }
      switch try await FastAttemptRunner.run(budgetSeconds: fast.budgetSeconds, send: send) {
      case .success(let answer):
        let served: FastPolishOutcome = answer.served ? .served : .notServed
        FastAttemptRunner.log(provider: "openai", model: config.model, outcome: served, detail: nil)
        return answer.0.with(fastPolish: served)
      case .failure(.refused):
        FastModeRefusals.record(.openAI, model: config.model)
        outcome = .refused
      case .failure(.notServed(let why)):
        outcome = .notServed
        detail = why
      }
    }
    FastAttemptRunner.log(provider: "openai", model: config.model, outcome: outcome, detail: detail)
    // A Faster polish that falls back asks for standard speed outright: an omitted tier would
    // take the OpenAI project's own default, which may be the paid fast lane.
    let result = try await performWithRetry(
      apiKey: apiKey, messages: messages, config: config, callNumber: callNumber,
      serviceTier: Self.standardServiceTier)
    return result.with(fastPolish: outcome)
  }

  public func polish(
    envelope: PromptEnvelope,
    config: LLMProviderConfig,
    onToken: (@Sendable (String) -> Void)?
  ) async throws -> LLMResult {
    guard let pair = envelope.asSingleTurn() else {
      // Fallback: join all messages (should not happen for OpenAI)
      let text = envelope.messages.filter { $0.role == .user }.map(\.content).joined()
      let system = envelope.messages.filter { $0.role == .system }.map(\.content).joined(
        separator: "\n")
      return try await polish(
        text: text,
        instructions: PolishInstructions(systemPrompt: system),
        config: config,
        onToken: onToken
      )
    }
    return try await polish(
      text: pair.user,
      instructions: PolishInstructions(systemPrompt: pair.system ?? ""),
      config: config,
      onToken: onToken
    )
  }

  // MARK: - Request construction

  /// Build the Chat Completions body for `config`, honoring the model's
  /// temperature policy and any omissions (memoized or same-call strips).
  /// Static and pure for fixture testing.
  static func makeRequestBody(
    config: LLMProviderConfig,
    list: CloudModelList?,
    messages: [[String: String]],
    omitting: Set<String> = [],
    serviceTier: String? = nil
  ) -> [String: Any] {
    let capabilities = LLMProvider.openAI.modelCapabilities(model: config.model, list: list)

    var body: [String: Any] = [
      "model": config.model,
      "messages": messages,
      "store": false,
    ]
    // #5393: set only by a Faster polish fallback. Nil keeps today's body byte for byte.
    if let serviceTier {
      body["service_tier"] = serviceTier
    }
    // #1710: only `.capped` serializes a limit; `.providerDefault` sends
    // none, so the provider's own per-model maximum applies.
    if case .capped(let value) = config.outputTokens {
      body["max_completion_tokens"] = value
    }
    if capabilities.temperaturePolicy == .include && !omitting.contains("temperature") {
      body["temperature"] = config.temperature
    }
    // #1770: reasoning effort now travels in the shared `thinking` value.
    // Only `.effort` is OpenAI's dialect — Gemini's `.budget`/`.level` can
    // never reach here, and `nil` means send nothing. Behaviour is unchanged;
    // the strip-and-retry allowlist still governs omission (#1330).
    if case .effort(let value) = config.thinking, !omitting.contains("reasoning_effort") {
      body["reasoning_effort"] = value
    }
    return body
  }

  /// #5393: OpenAI's request value for its standard lane.
  static let standardServiceTier = "default"
  /// #5393: OpenAI's request value for its fast lane.
  static let fastServiceTier = "fast"
  /// #5393: the reply echoes that mean the fast lane answered. Models up to GPT-5.6 echo
  /// `priority` for a fast request (OpenAI Fast mode guide); later models echo `fast`.
  static let servedEchoes: Set<String> = ["fast", "priority"]

  /// #5393: the Responses API body for one fast-lane send. Same policy as
  /// `makeRequestBody` (temperature, reasoning effort, output cap, memoized omissions), in
  /// the Responses vocabulary, plus `service_tier: "fast"`.
  static func makeResponsesRequestBody(
    config: LLMProviderConfig,
    list: CloudModelList?,
    messages: [[String: String]],
    omitting: Set<String> = []
  ) -> [String: Any] {
    let capabilities = LLMProvider.openAI.modelCapabilities(model: config.model, list: list)
    var body: [String: Any] = [
      "model": config.model,
      "input": messages,
      "store": false,
      "service_tier": fastServiceTier,
    ]
    if case .capped(let value) = config.outputTokens {
      body["max_output_tokens"] = value
    }
    if capabilities.temperaturePolicy == .include && !omitting.contains("temperature") {
      body["temperature"] = config.temperature
    }
    if case .effort(let value) = config.thinking, !omitting.contains("reasoning_effort") {
      body["reasoning"] = ["effort": value]
    }
    return body
  }

  /// #5393: one fast-lane send on the Responses API. No retries and no strip-and-retry: a
  /// failure is the caller's cue to send the standard request. A 400 naming an allowlisted
  /// param it sent is still learned, so the next Faster polish omits it.
  func fastSend(
    apiKey: String, messages: [[String: String]], config: LLMProviderConfig, callNumber: Int
  ) async throws -> FastSendResult {
    let omitting = Self.memoizedOmissions(model: config.model)
    let body = Self.makeResponsesRequestBody(
      config: config, list: cloudModelList, messages: messages, omitting: omitting)
    guard let url = URL(string: Self.responsesURL) else {
      throw LLMError.requestFailed("Invalid OpenAI URL")
    }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONSerialization.data(withJSONObject: body)

    let collector = LLMTaskMetricsCollector()
    var statusForLog = "fast_pending"
    defer {
      let line = LLMTaskMetricsCollector.format(
        provider: "openai", model: config.model, callNumber: callNumber,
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
    let bodyString = String(data: data, encoding: .utf8) ?? ""
    guard http.statusCode == 200 else {
      if http.statusCode == 400, Self.isFastLaneRefusal(errorBody: bodyString) {
        return .refused
      }
      if http.statusCode == 400,
        let param = Self.responsesStrippableParam(errorBody: bodyString, sentBody: body)
      {
        Self.recordOmission(model: config.model, param: param)
      }
      throw LLMError.classified(Self.classify(statusCode: http.statusCode, bodyString: bodyString))
    }
    do {
      let parsed = try Self.parseResponsesSuccess(data: data)
      return .answered(
        LLMResult(polishedText: parsed.text),
        served: parsed.serviceTier.map(Self.servedEchoes.contains) ?? false)
    } catch {
      statusForLog = "fast_error_after_200:\(Self.shortError(error))"
      throw error
    }
  }

  /// #5393: the weekly cloud model routine's fast probe: the same one send a Faster polish
  /// makes first, with no fallback.
  func fastProbe(envelope: PromptEnvelope, config: LLMProviderConfig) async throws -> FastSendResult {
    let apiKey = try getAPIKey(config: config)
    guard let pair = envelope.asSingleTurn() else {
      throw LLMError.requestFailed("OpenAI fast probe needs a single-turn prompt envelope")
    }
    let messages: [[String: String]] = [
      ["role": "system", "content": pair.system ?? ""], ["role": "user", "content": pair.user],
    ]
    return try await fastSend(
      apiKey: apiKey, messages: messages, config: config,
      callNumber: LLMNetworkSession.shared.nextCallNumber())
  }

  /// #5393: OpenAI's refusal of the fast lane for a model: HTTP 400 whose structured error
  /// names `service_tier`. Any other 400 is not a refusal.
  static func isFastLaneRefusal(errorBody: String) -> Bool {
    guard let data = errorBody.data(using: .utf8),
      let envelope = try? JSONDecoder().decode(OpenAIErrorEnvelope.self, from: data)
    else { return false }
    return envelope.error.param == "service_tier"
  }

  /// #5393: the Chat Completions name of an allowlisted param a Responses 400 rejected, when
  /// that param was sent. Responses names reasoning effort `reasoning.effort`.
  static func responsesStrippableParam(errorBody: String, sentBody: [String: Any]) -> String? {
    var sent: Set<String> = []
    if sentBody["temperature"] != nil { sent.insert("temperature") }
    if sentBody["reasoning"] != nil { sent.insert("reasoning_effort") }
    let renamed = errorBody.replacingOccurrences(
      of: "\"reasoning.effort\"", with: "\"reasoning_effort\"")
    return strippableParam(fromErrorBody: renamed, sentParams: sent)
  }

  /// #5393: a 200 from the Responses API. An `incomplete` answer (the output cap) is refused
  /// before any text is read, as Chat Completions refuses `finish_reason: "length"`.
  static func parseResponsesSuccess(data: Data) throws -> (text: String, serviceTier: String?) {
    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    if (json?["status"] as? String) == "incomplete" {
      throw LLMError.classified(.outputTruncated)
    }
    guard let output = json?["output"] as? [[String: Any]] else {
      throw LLMError.emptyResponse
    }
    let text =
      output
      .filter { $0["type"] as? String == "message" }
      .flatMap { ($0["content"] as? [[String: Any]]) ?? [] }
      .filter { $0["type"] as? String == "output_text" }
      .compactMap { $0["text"] as? String }
      .joined()
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { throw LLMError.emptyResponse }
    return (text, json?["service_tier"] as? String)
  }

  private func makeRequest(
    apiKey: String, body: [String: Any]
  ) throws -> URLRequest {
    guard let url = URL(string: baseURL) else {
      throw LLMError.requestFailed("Invalid OpenAI URL")
    }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    // #2635: no per-request timeout. `LLMNetworkSession`'s configuration owns
    // the idle ceiling for every request on the shared session, and a
    // per-request value would SHADOW it (measured; see that file).
    return request
  }

  // MARK: - Retry

  private func performWithRetry(
    apiKey: String,
    messages: [[String: String]],
    config: LLMProviderConfig,
    callNumber givenCallNumber: Int? = nil,
    serviceTier: String? = nil,
    maxRetries defaultRetries: Int = LLMRetryPolicy.defaultMaxRetries,
    delays: [UInt64] = LLMRetryPolicy.defaultDelays
  ) async throws -> LLMResult {
    // Allocate the call number once per logical polish. Transient retries
    // AND shape-strip re-issues reuse the same number so logs never mistake
    // one logical polish for multiple independent calls; each physical
    // request still emits its own metrics line via executeOnce. A Faster polish
    // fallback passes the number its fast send used (#5393).
    let callNumber = givenCallNumber ?? LLMNetworkSession.shared.nextCallNumber()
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
            "OpenAI retry \(attempt)/\(maxRetries) after \(delay / 1_000_000)ms (model=\(config.model))",
            level: .verbose, category: "LLM"
          )
        }
        try await Task.sleep(nanoseconds: delay)
      }

      do {
        // Inner shape loop: a qualifying unsupported-param 400 rebuilds the
        // body without the rejected param and re-issues immediately. Bounded
        // by the allowlist size; does not consume a transient attempt.
        var stripsThisCall = 0
        while true {
          let omitting = Self.memoizedOmissions(model: config.model)
          let body = Self.makeRequestBody(
            config: config, list: cloudModelList, messages: messages, omitting: omitting,
            serviceTier: serviceTier)
          let sentStrippable = Self.strippableParams.filter { body[$0] != nil }
          let request = try makeRequest(apiKey: apiKey, body: body)

          switch try await executeOnce(
            request: request, config: config, callNumber: callNumber)
          {
          case .success(let result):
            // #2641: a retry that RECOVERED is the row nothing else records.
            if attempt > 0 {
              LLMRetryPolicy.reportRetry(
                keychainManager.telemetrySink, provider: .openAI, retrying: lastError,
                attempt: attempt, delayNanoseconds: sleptBeforeAttempt, succeeded: true)
            }
            return result

          case .httpFailure(let statusCode, let bodyString):
            if statusCode == 400,
              stripsThisCall < Self.strippableParams.count,
              let param = Self.strippableParam(
                fromErrorBody: bodyString, sentParams: sentStrippable)
            {
              stripsThisCall += 1
              let firstStripForModel = Self.recordOmission(model: config.model, param: param)
              if firstStripForModel {
                Task {
                  await AppLogger.shared.log(
                    "OpenAI request shape adapted model=\(config.model) omitted_param=\(param)",
                    level: .info, category: "LLM"
                  )
                }
              }
              continue
            }

            // #945: read the body INSIDE the error arm so the classifier can
            // split the ambiguous pairs (out-of-credits vs rate-limited on
            // 429; too-long vs generic 400).
            #if DEBUG
              let truncated = String(bodyString.prefix(200))
              Task {
                await AppLogger.shared.log(
                  "OpenAI HTTP \(statusCode): \(truncated)",
                  level: .verbose, category: "LLM"
                )
              }
            #else
              Task {
                await AppLogger.shared.log(
                  "OpenAI HTTP \(statusCode)",
                  level: .verbose, category: "LLM"
                )
              }
            #endif
            throw LLMError.classified(
              Self.classify(statusCode: statusCode, bodyString: bodyString))
          }
        }
      } catch {
        if attempt > 0 {
          LLMRetryPolicy.reportRetry(
            keychainManager.telemetrySink, provider: .openAI, retrying: lastError,
            attempt: attempt, delayNanoseconds: sleptBeforeAttempt, succeeded: false)
        }
        lastError = error
        if !LLMRetryPolicy.isRetryable(error) { throw error }
      }
    }
    throw lastError ?? LLMError.requestFailed("All retries exhausted")
  }

  /// One physical HTTP exchange. Owns its own metrics collector, status
  /// token, and metrics-line defer, so every request — transient retry or
  /// shape-strip re-issue — emits exactly one task_metrics line under the
  /// shared logical call number.
  private enum AttemptOutcome {
    case success(LLMResult)
    case httpFailure(statusCode: Int, body: String)
  }

  private func executeOnce(
    request: URLRequest,
    config: LLMProviderConfig,
    callNumber: Int
  ) async throws -> AttemptOutcome {
    let collector = LLMTaskMetricsCollector()
    var statusForLog = "pending"
    defer {
      let line = LLMTaskMetricsCollector.format(
        provider: "openai", model: config.model, callNumber: callNumber,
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

    if httpResponse.statusCode == 200 {
      // Parse inside the defer scope so a malformed 200 payload
      // (e.g. content-moderation refusal, unexpected schema)
      // updates statusForLog to error_after_200 before the
      // metrics line is written (Codex GitHub review P2).
      do {
        return .success(try Self.parseSuccess(data: data, config: config))
      } catch {
        statusForLog = "error_after_200:\(Self.shortError(error))"
        throw error
      }
    }

    return .httpFailure(
      statusCode: httpResponse.statusCode,
      body: String(data: data, encoding: .utf8) ?? ""
    )
  }

  // MARK: - Unsupported-param recovery

  private struct OpenAIErrorEnvelope: Decodable {
    struct APIError: Decodable {
      let type: String?
      let param: String?
      let code: String?
    }
    let error: APIError
  }

  /// Extract the parameter a 400 body rejects, iff it qualifies for the
  /// strip-retry: allowlisted, actually sent, and the structured error does
  /// not contradict the unsupported-param reading. `code` MAY be absent —
  /// the public API reference does not document the 400 schema and our
  /// recorded evidence proves only `param` (#1330) — so fail open on a
  /// missing code and closed on a contradicting one.
  static func strippableParam(
    fromErrorBody body: String,
    sentParams: Set<String>
  ) -> String? {
    let allowedCodes: Set<String> = ["unsupported_parameter", "unsupported_value"]

    guard
      let data = body.data(using: .utf8),
      let envelope = try? JSONDecoder().decode(OpenAIErrorEnvelope.self, from: data),
      let param = envelope.error.param,
      Self.strippableParams.contains(param),
      sentParams.contains(param)
    else {
      return nil
    }
    guard envelope.error.type == nil || envelope.error.type == "invalid_request_error" else {
      return nil
    }
    guard envelope.error.code == nil || allowedCodes.contains(envelope.error.code!) else {
      return nil
    }
    return param
  }

  static func memoizedOmissions(model: String) -> Set<String> {
    paramMemo.withLock { $0[model] ?? [] }
  }

  /// Record a rejected param for `model`. Returns true when newly learned
  /// (first strip for this model+param this run), so callers log once.
  @discardableResult
  static func recordOmission(model: String, param: String) -> Bool {
    paramMemo.withLock { memo in
      memo[model, default: []].insert(param).inserted
    }
  }

  /// Test hook: clear learned omissions for one model so scripted transport
  /// tests stay independent even though the memo is process-global.
  static func resetOmissions(model: String) {
    _ = paramMemo.withLock { $0.removeValue(forKey: model) }
  }

  /// Parse a successful OpenAI 200 response into an LLMResult.
  /// Throws `LLMError.emptyResponse` on missing/empty content so the retry
  /// caller can mark statusForLog as error_after_200.
  ///
  /// Emptiness is checked on the TRIMMED content, not the raw string (#1710):
  /// a whitespace/newline-only response has a non-empty raw string but is a
  /// successful-looking empty result once this function trims it into the
  /// final `LLMResult` — checking the untrimmed value would let that case
  /// through as a false "success" and hide a real provider failure from the
  /// pipeline's fallback logic. Mirrors `ClaudeConnector.extractResponseText`.
  private static func parseSuccess(
    data: Data, config: LLMProviderConfig
  ) throws -> LLMResult {
    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    guard let choices = json?["choices"] as? [[String: Any]] else {
      throw LLMError.emptyResponse
    }

    // #1710: a length-stop is a PARTIAL rewrite — pasting it would silently
    // delete the tail of the dictation. Reject whole; the pipeline keeps the
    // complete pre-polish text. Checked BEFORE the content guard (cloud
    // review P2): a reasoning model can burn the whole budget on hidden
    // thinking and return NO visible content — that is a provider condition
    // (non-alerting outputTruncated), never our alerting emptyResponse.
    if let finishReason = choices.first?["finish_reason"] as? String,
      finishReason == "length"
    {
      Task {
        await AppLogger.shared.log(
          "WARNING: OpenAI response truncated; rejecting partial output "
            + "(finish_reason=length, model=\(config.model), policy=\(config.outputTokens))",
          level: .info, category: "LLM"
        )
      }
      throw LLMError.classified(.outputTruncated)
    }

    guard let message = choices.first?["message"] as? [String: Any],
      let content = message["content"] as? String,
      !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
      throw LLMError.emptyResponse
    }

    return LLMResult(
      polishedText: content.trimmingCharacters(in: .whitespacesAndNewlines)
    )
  }

  /// Short error token for diagnostic log lines. Mirrors GeminiConnector.shortError.
  static func shortError(_ error: Error) -> String {
    if let urlError = error as? URLError {
      return "urlerror_\(urlError.code.rawValue)"
    }
    if error is CancellationError {
      return "cancelled"
    }
    return "\(type(of: error))"
  }

  /// Pure status+body -> reason classifier (#945). Unit-testable without network
  /// mocking: feed `(Int, String)` fixtures. `internal` so the same-module
  /// connector throws it and `@testable` tests assert it.
  static func classify(statusCode: Int, bodyString: String) -> PolishFailureReason {
    switch statusCode {
    case 401:
      return .apiKeyRejected
    case 403:
      return .accessDenied
    case 404:
      return .modelUnavailable
    case 429:
      // Split rate-limit vs out-of-credits by the body's `error.type`.
      return bodyString.contains("insufficient_quota") ? .outOfCredits : .rateLimited
    case 400:
      if bodyString.contains("context_length_exceeded") { return .inputTooLong }
      if bodyString.contains("content_filter") || bodyString.contains("content_policy") {
        return .contentBlocked
      }
      return .badRequest
    case 500...599:
      return .providerServerError
    default:
      return (400...499).contains(statusCode) ? .badRequest : .unknown
    }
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
      // provider, so `apiKeyKeychainId` is never nil in production (#1446). Classify
      // by what the STORE says, not by whether an id was passed.
      throw LLMError.classified(.apiKeyMissing)
    } catch {
      // A key IS stored but could not be read (corrupt entry, locked Keychain,
      // missing entitlement, migration bug). The user sees the same notice as the
      // no-key case — re-entering the key in Settings fixes both — but this one is
      // OUR defect and keeps its own alerting fingerprint (#1446).
      throw LLMError.classified(.apiKeyUnreadable)
    }
  }
}
