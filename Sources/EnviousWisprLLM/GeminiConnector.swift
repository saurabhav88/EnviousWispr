import EnviousWisprCore
import Foundation

/// Google Gemini API connector for transcript polishing.
/// Uses Server-Sent Events (SSE) streaming for lower perceived latency.
public struct GeminiConnector: TranscriptPolisher {
  /// Transport seam (#4353 PR 5): one physical BATCH HTTP exchange, as `OpenAIConnector` has.
  /// The weekly cloud model routine (which polishes without `onToken`) and scripted tests
  /// inject it; production always uses the shared session. The streaming path is unchanged.
  typealias RequestExecutor = @Sendable (
    URLRequest,
    LLMTaskMetricsCollector
  ) async throws -> (Data, URLResponse)

  private let keychainManager: KeychainManager
  private let requestExecutor: RequestExecutor
  private let baseURL = "https://generativelanguage.googleapis.com/v1beta/models"

  public init(keychainManager: KeychainManager = KeychainManager()) {
    self.keychainManager = keychainManager
    self.requestExecutor = { request, collector in
      try await LLMNetworkSession.shared.session.data(for: request, delegate: collector)
    }
  }

  /// Test seam. Production callers use the public init.
  init(keychainManager: KeychainManager, requestExecutor: @escaping RequestExecutor) {
    self.keychainManager = keychainManager
    self.requestExecutor = requestExecutor
  }

  public func polish(
    text: String,
    instructions: PolishInstructions,
    config: LLMProviderConfig,
    onToken: (@Sendable (String) -> Void)?
  ) async throws -> LLMResult {
    let apiKey = try getAPIKey(config: config)

    // Use streaming endpoint when onToken callback is provided, batch otherwise
    let endpoint = onToken != nil ? "streamGenerateContent?alt=sse" : "generateContent"
    guard let url = URL(string: "\(baseURL)/\(config.model):\(endpoint)") else {
      throw LLMError.requestFailed("Invalid URL for model: \(config.model)")
    }

    // Use systemInstruction for the system prompt so Flash models follow
    // instructions precisely rather than treating the combined message as a
    // summarization task.
    let generationConfig = Self.makeGenerationConfig(config: config)

    let body = Self.makeRequestBody(
      text: text,
      systemPrompt: instructions.systemPrompt,
      generationConfig: generationConfig
    )

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    // #2635: no per-request timeout. `LLMNetworkSession`'s configuration owns
    // the idle ceiling for every request on the shared session, and a
    // per-request value would SHADOW it (measured; see that file).

    // Allocate the call number once per logical polish. Retries reuse the
    // same number so logs never mistake a retried polish for multiple
    // independent calls (see Codex review finding P3).
    let callNumber = LLMNetworkSession.shared.nextCallNumber()

    return try await performWithRetry(config: config) {
      if let onToken {
        return try await self.polishStreaming(
          request: request, config: config, callNumber: callNumber, onToken: onToken
        )
      } else {
        return try await self.polishBatch(
          request: request, config: config, callNumber: callNumber
        )
      }
    }
  }

  public func polish(
    envelope: PromptEnvelope,
    config: LLMProviderConfig,
    onToken: (@Sendable (String) -> Void)?
  ) async throws -> LLMResult {
    guard let pair = envelope.asSingleTurn() else {
      // Fallback: join messages (should not happen for Gemini)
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

  /// Build the generationConfig for `config` (#1710). Static and pure for
  /// fixture testing: `.capped` serializes `maxOutputTokens`;
  /// `.providerDefault` omits it so the provider's own per-model maximum
  /// applies. Thinking budget passes through unchanged.
  static func makeGenerationConfig(config: LLMProviderConfig) -> [String: Any] {
    var generationConfig: [String: Any] = [
      "temperature": config.temperature
    ]
    if case .capped(let value) = config.outputTokens {
      generationConfig["maxOutputTokens"] = value
    }
    // #1770: Gemini speaks TWO thinking dialects and refuses the other one.
    // 2.5 takes an integer `thinkingBudget`; 3.x takes a string `thinkingLevel`
    // and rejects `thinkingBudget: 0` outright (400) — which was exactly what
    // we sent every 3.x model before that fix, in the configuration essentially
    // every user ran. (#1831 later removed the toggle that named that
    // configuration; the values it sent are now the only values.) Which dialect
    // a model speaks is decided by `LLMModelCapabilities`, never here.
    switch config.thinking {
    case .budget(let value):
      generationConfig["thinkingConfig"] = ["thinkingBudget": value]
    case .level(let value):
      generationConfig["thinkingConfig"] = ["thinkingLevel": value]
    case .effort, .none:
      // `.effort` is OpenAI's dialect and never reaches Gemini; `nil` is the
      // deliberate "send no thinking field" case, which every measured Gemini
      // model accepts.
      break
    }
    return generationConfig
  }

  static func makeRequestBody(
    text: String,
    systemPrompt: String,
    generationConfig: [String: Any]
  ) -> [String: Any] {
    var body: [String: Any] = [
      "systemInstruction": [
        "parts": [["text": systemPrompt]]
      ],
      "generationConfig": generationConfig,
      "store": false,
    ]

    // When ${transcript} placeholder is used, LLMPolishStep resolves the full
    // prompt into systemPrompt and passes text as "". In that case we send a
    // minimal contents array; otherwise the transcript goes in contents.
    if text.isEmpty {
      body["contents"] = [
        ["parts": [["text": "Polish the transcript per the system instructions."]]]
      ]
    } else {
      body["contents"] = [["parts": [["text": text]]]]
    }

    return body
  }

  // MARK: - SSE Streaming

  private func polishStreaming(
    request: URLRequest,
    config: LLMProviderConfig,
    callNumber: Int,
    onToken: @Sendable (String) -> Void
  ) async throws -> LLMResult {
    let session = LLMNetworkSession.shared.session
    let collector = LLMTaskMetricsCollector()
    var statusForLog = "pending"
    defer {
      let line = LLMTaskMetricsCollector.format(
        provider: "gemini", model: config.model, callNumber: callNumber,
        status: statusForLog, metrics: collector.metrics
      )
      Task { await AppLogger.shared.log(line, level: .info, category: "LLM") }
    }

    let stream: URLSession.AsyncBytes
    let response: URLResponse
    do {
      (stream, response) = try await session.bytes(for: request, delegate: collector)
    } catch {
      statusForLog = "error:\(Self.shortError(error))"
      throw error
    }

    guard let httpResponse = response as? HTTPURLResponse else {
      statusForLog = "error:non_http_response"
      throw LLMError.requestFailed("Invalid response")
    }
    statusForLog = String(httpResponse.statusCode)

    // From here on the stream may throw (mid-response timeout, disconnect,
    // cancellation). Capture that outcome in statusForLog before the defer
    // fires so the diagnostic does not record a mid-stream failure as a
    // successful 200 (Codex review finding P2).
    if httpResponse.statusCode != 200 {
      do {
        var errorBody = ""
        for try await line in stream.lines {
          errorBody += line
        }
        try Self.handleHTTPError(statusCode: httpResponse.statusCode, body: errorBody)
      } catch {
        statusForLog = Self.bodyFailureStatus(
          httpStatus: httpResponse.statusCode, error: error)
        throw error
      }
    }

    // #1710: accumulation, truncation rejection, and failure-status
    // recording live in ONE production authority (`streamBodyPhase`), so a
    // truncated stream records error_after_200, never a false 200 — and
    // tests drive the same function.
    let streamed = try await Self.streamBodyPhase(
      lines: stream.lines, statusCode: httpResponse.statusCode, config: config,
      onToken: onToken, recordStatus: { statusForLog = $0 })
    let fullText = streamed.text

    // Trimmed, not raw (#1710): see extractBatchResponseText's doc comment
    // for why a whitespace/newline-only accumulation must not pass as a
    // successful result.
    guard !fullText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      statusForLog = "error_after_\(httpResponse.statusCode):empty_response"
      throw LLMError.emptyResponse
    }

    return LLMResult(
      polishedText: fullText.trimmingCharacters(in: .whitespacesAndNewlines),
      stoppedEarly: Self.endedEarly(finishReason: streamed.finishReason)
    )
  }

  // MARK: - Batch (non-streaming)

  private func polishBatch(
    request: URLRequest,
    config: LLMProviderConfig,
    callNumber: Int
  ) async throws -> LLMResult {
    let collector = LLMTaskMetricsCollector()
    var statusForLog = "pending"
    defer {
      let line = LLMTaskMetricsCollector.format(
        provider: "gemini", model: config.model, callNumber: callNumber,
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

    // #1710: the ENTIRE post-header body phase — non-200 classification,
    // extraction, truncation rejection, and failure-status recording — is
    // ONE production authority (`batchBodyPhase`); a failed call can never
    // record a successful-looking 200, and tests drive the same function.
    let extracted = try Self.batchBodyPhase(
      data: data, statusCode: httpResponse.statusCode, config: config,
      recordStatus: { statusForLog = $0 })

    return LLMResult(
      polishedText: extracted.text.trimmingCharacters(in: .whitespacesAndNewlines),
      stoppedEarly: Self.endedEarly(finishReason: extracted.finishReason)
    )
  }

  /// Pure success-body parser for the non-streaming path (#1710, mirroring
  /// `ClaudeConnector.extractResponseText`). Extracted out of `polishBatch`
  /// so the emptiness edge case is unit-testable directly against `Data`
  /// literals without a transport seam (neither Gemini nor Claude has one —
  /// see `ClaudeConnectorTests.swift`).
  ///
  /// Emptiness is checked on the TRIMMED text, not the raw joined text: a
  /// whitespace/newline-only response has a non-empty raw string but is a
  /// successful-looking empty result once `polishBatch` trims it into the
  /// final `LLMResult` — checking the untrimmed value here would let that
  /// case through as a false "success" and hide a real provider failure
  /// from the pipeline's fallback logic.
  static func extractBatchResponseText(
    from data: Data
  ) throws -> (text: String, finishReason: String?) {
    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    guard let candidates = json?["candidates"] as? [[String: Any]],
      let candidate = candidates.first,
      let content = candidate["content"] as? [String: Any],
      let candidateParts = content["parts"] as? [[String: Any]]
    else {
      throw LLMError.emptyResponse
    }
    let text =
      candidateParts
      .filter { $0["thought"] as? Bool != true }
      .compactMap { $0["text"] as? String }
      .joined()
    let finishReason = candidate["finishReason"] as? String
    // #1710 cloud review P2: an empty body that ALSO carries MAX_TOKENS is a
    // provider condition (thinking consumed the whole budget) — return it so
    // the body phase classifies it as outputTruncated, never as our alerting
    // emptyResponse. Empty WITHOUT the marker stays emptyResponse.
    guard
      finishReason == "MAX_TOKENS"
        || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
      throw LLMError.emptyResponse
    }
    return (text, finishReason)
  }

  // MARK: - Shared

  /// The REAL streaming accumulation/detection loop (#1710): consumes SSE
  /// lines, concatenates non-thought text fragments (forwarding each to
  /// `onToken`), and captures the final chunk's `finishReason`. Generic over
  /// the line sequence so tests can drive it with a fixture stream while
  /// production passes `URLSession.AsyncBytes.lines` — one parser, no
  /// test-only duplicate.
  static func accumulateSSELines<S: AsyncSequence>(
    _ lines: S, onToken: @Sendable (String) -> Void
  ) async throws -> (text: String, finishReason: String?) where S.Element == String {
    var text = ""
    var finishReason: String?

    for try await line in lines {
      // SSE format: lines prefixed with "data: " contain JSON
      // Empty lines delimit events, lines starting with ":" are comments
      // #5005: the SSE field is `data:` with ONE optional space. A dropped final `STOP` would
      // mark a complete reply unfinished, which a translation refuses.
      guard line.hasPrefix("data:") else { continue }
      var payload = line.dropFirst(5)
      if payload.first == " " { payload = payload.dropFirst() }
      let jsonString = String(payload)

      guard let jsonData = jsonString.data(using: .utf8),
        let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
        let candidates = json["candidates"] as? [[String: Any]],
        let firstCandidate = candidates.first
      else {
        continue
      }

      // Extract text fragments from this chunk, skipping thought parts
      if let content = firstCandidate["content"] as? [String: Any],
        let parts = content["parts"] as? [[String: Any]]
      {
        for part in parts {
          if part["thought"] as? Bool == true { continue }
          if let textFragment = part["text"] as? String {
            text += textFragment
            onToken(textFragment)
          }
        }
      }

      // Check finishReason — present only in the final chunk
      if let reason = firstCandidate["finishReason"] as? String {
        finishReason = reason
      }
    }
    return (text, finishReason)
  }

  /// #1710: a MAX_TOKENS stop is a PARTIAL rewrite — reject whole; the
  /// pipeline keeps the complete pre-polish text. Called with `try` INSIDE
  /// both post-200 do blocks so the catch stamps `error_after_200`, never a
  /// successful-looking 200. Static and pure (plus a fire-and-forget log)
  /// for fixture testing.
  static func rejectTruncationIfNeeded(
    finishReason: String?, config: LLMProviderConfig
  ) throws {
    guard finishReason == "MAX_TOKENS" else { return }
    Task {
      await AppLogger.shared.log(
        "WARNING: Gemini response truncated; rejecting partial output "
          + "(finishReason=MAX_TOKENS, model=\(config.model), policy=\(config.outputTokens))",
        level: .info, category: "LLM"
      )
    }
    throw LLMError.classified(.outputTruncated)
  }

  /// #5005: a reply Gemini did not finish. Only `STOP` is a natural end. No finish reason at
  /// all means the stream closed before the final chunk; `CONTINUATION` says more output
  /// follows; `SAFETY`, `RECITATION`, `OTHER` and the rest stop mid-reply and can leave text
  /// already sent. (`MAX_TOKENS` throws in `rejectTruncationIfNeeded` before this is read.)
  /// The text is returned, not rejected, so same-language polish keeps today's behavior; a
  /// translation and a meeting summary refuse it through `LLMResult.stoppedEarly`, because
  /// the same-language length checks that caught a fragment do not run on a translation.
  static func endedEarly(finishReason: String?) -> Bool {
    finishReason != "STOP"
  }

  /// The diagnostics status a post-header body failure records (#1710). One
  /// authority used by every production body-failure path — both body-phase
  /// catches (`batchBodyPhase`, `streamBodyPhase`) and the streaming non-200
  /// error-body branch — so the error_after composition is directly testable
  /// against the production function.
  static func bodyFailureStatus(httpStatus: Int, error: Error) -> String {
    "error_after_\(httpStatus):\(shortError(error))"
  }

  /// The ENTIRE post-header batch body phase (#1710): non-200 classification,
  /// extraction, truncation rejection, and — on ANY failure — recording the
  /// exact production diagnostics status before rethrowing. One authority
  /// used verbatim by `polishBatch` and driven directly by tests, so a throw
  /// can never silently move outside the status-stamping scope.
  static func batchBodyPhase(
    data: Data, statusCode: Int, config: LLMProviderConfig,
    recordStatus: (String) -> Void
  ) throws -> (text: String, finishReason: String?) {
    do {
      if statusCode != 200 {
        let body = String(data: data, encoding: .utf8) ?? ""
        try handleHTTPError(statusCode: statusCode, body: body)
      }
      let extracted = try extractBatchResponseText(from: data)
      try rejectTruncationIfNeeded(finishReason: extracted.finishReason, config: config)
      return extracted
    } catch {
      recordStatus(bodyFailureStatus(httpStatus: statusCode, error: error))
      throw error
    }
  }

  /// Streaming twin of `batchBodyPhase` (#1710): accumulation, truncation
  /// rejection, and failure-status recording in one production authority.
  /// The non-200 error-body branch stays in `polishStreaming` (it consumes
  /// the same byte stream before any accumulation).
  static func streamBodyPhase<S: AsyncSequence>(
    lines: S, statusCode: Int, config: LLMProviderConfig,
    onToken: @Sendable (String) -> Void,
    recordStatus: (String) -> Void
  ) async throws -> (text: String, finishReason: String?) where S.Element == String {
    do {
      let accumulated = try await accumulateSSELines(lines, onToken: onToken)
      try rejectTruncationIfNeeded(finishReason: accumulated.finishReason, config: config)
      return accumulated
    } catch {
      recordStatus(bodyFailureStatus(httpStatus: statusCode, error: error))
      throw error
    }
  }

  private static func handleHTTPError(statusCode: Int, body: String) throws -> Never {
    #if DEBUG
      let truncated = String(body.prefix(200))
      Task {
        await AppLogger.shared.log(
          "Gemini HTTP \(statusCode): \(truncated)",
          level: .verbose, category: "LLM"
        )
      }
    #else
      Task {
        await AppLogger.shared.log(
          "Gemini HTTP \(statusCode)",
          level: .verbose, category: "LLM"
        )
      }
    #endif
    throw Self.polishError(statusCode: statusCode, bodyString: body)
  }

  /// #3438: the error a failed polish request throws. A rejection Google states in its own
  /// structure (HTTP 401, or a 400 whose `google.rpc.ErrorInfo` reason is API_KEY_INVALID) is
  /// the TYPED `invalidAPIKey`; it shows and counts exactly as before (`PolishFailureReason.from`
  /// maps it to `.apiKeyRejected`). A rejection read from body TEXT alone stays `.classified`.
  static func polishError(statusCode: Int, bodyString: String) -> LLMError {
    if statusCode == 401
      || (statusCode == 400
        && LLMModelDiscovery.geminiErrorInfoReasons(bodyString).contains("API_KEY_INVALID"))
    {
      return .invalidAPIKey
    }
    return .classified(classify(statusCode: statusCode, bodyString: bodyString))
  }

  /// Pure status+body -> reason classifier (#945). Gemini's 429
  /// `RESOURCE_EXHAUSTED` does NOT cleanly split rate-limit vs quota, so it maps
  /// to the honest `rateLimitedOrQuota` rather than guessing (which is how the
  /// old code recreated the out-of-credits-told-to-wait bug). Content-safety on a
  /// non-200 is best-effort; a 200-with-`promptFeedback.blockReason` still
  /// degrades to `emptyResponse` in the success parse (deferred enhancement).
  /// Unit-testable without network mocking.
  static func classify(statusCode: Int, bodyString: String) -> PolishFailureReason {
    switch statusCode {
    case 400:
      if bodyString.contains("API_KEY_INVALID") { return .apiKeyRejected }
      if bodyString.contains("exceeds the maximum number of tokens") { return .inputTooLong }
      if bodyString.contains("PROHIBITED_CONTENT") || bodyString.contains("blockReason") {
        return .contentBlocked
      }
      return .badRequest
    case 401:
      return .apiKeyRejected
    case 403:
      return .accessDenied
    case 404:
      return .modelUnavailable
    case 429:
      return .rateLimitedOrQuota
    case 500...599:
      return .providerServerError
    default:
      return (400...499).contains(statusCode) ? .badRequest : .unknown
    }
  }

  /// Short error token for diagnostic log lines. Prefers URLError.code.rawValue
  /// for network errors (e.g. -1001 for timeout, -1009 for offline); falls back
  /// to the Swift type name. Never a full localized message.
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
            "Gemini retry \(attempt)/\(maxRetries) after \(delay / 1_000_000)ms (model=\(config.model))",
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
            keychainManager.telemetrySink, provider: .gemini, retrying: lastError,
            attempt: attempt, delayNanoseconds: sleptBeforeAttempt, succeeded: true)
        }
        return result
      } catch {
        if attempt > 0 {
          LLMRetryPolicy.reportRetry(
            keychainManager.telemetrySink, provider: .gemini, retrying: lastError,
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
