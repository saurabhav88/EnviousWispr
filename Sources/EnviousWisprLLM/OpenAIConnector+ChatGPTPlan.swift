import EnviousWisprCore
import Foundation

/// #5394: polish on the person's ChatGPT plan ("Sign in with ChatGPT"). OpenAI's documented
/// open-source contract: the Responses API with the plan's access token, `store: false`,
/// `stream: true`, the system prompt in `instructions`, and none of the sampling, output-cap or
/// service-tier fields, which the plan refuses.
extension OpenAIConnector {
  func polishOnChatGPTPlan(
    text: String, systemPrompt: String, config: LLMProviderConfig
  ) async throws -> LLMResult {
    // OpenAI asks apps to stop sending plan requests after these answers; the person clears them.
    switch await chatGPTSession.planBlock() {
    case .limitReached?: throw LLMError.classified(.planLimitReached)
    case .notEligible?: throw LLMError.classified(.planNotEligible)
    case nil: break
    }
    var token = try await planToken { try await chatGPTSession.accessToken() }
    let body = Self.makePlanRequestBody(config: config, systemPrompt: systemPrompt, text: text)
    let callNumber = LLMNetworkSession.shared.nextCallNumber()
    let maxRetries = config.maxRetries ?? LLMRetryPolicy.defaultMaxRetries
    let delays = LLMRetryPolicy.defaultDelays
    var refreshed = false
    var attempt = 0
    var lastError: (any Error)?
    while true {
      do {
        let result = try await planSend(
          token: token.value, body: body, config: config, callNumber: callNumber)
        if attempt > 0 {
          LLMRetryPolicy.reportRetry(
            keychainManager.telemetrySink, provider: .openAI, retrying: lastError,
            attempt: attempt, delayNanoseconds: delays[min(attempt - 1, delays.count - 1)],
            succeeded: true)
        }
        return result
      } catch PlanSendError.unauthorized where !refreshed {
        // One refresh and one resend. Only OpenAI's terminal refresh answer signs the person
        // out; the store decides that.
        refreshed = true
        token = try await planToken { [token] in
          try await chatGPTSession.tokenAfterRejection(of: token)
        }
        continue
      } catch PlanSendError.unauthorized {
        throw LLMError.classified(.accessDenied)
      } catch {
        if attempt > 0 {
          LLMRetryPolicy.reportRetry(
            keychainManager.telemetrySink, provider: .openAI, retrying: lastError,
            attempt: attempt, delayNanoseconds: delays[min(attempt - 1, delays.count - 1)],
            succeeded: false)
        }
        if let block = Self.planBlock(for: error) {
          await chatGPTSession.planRefused(block, token: token)
        }
        guard attempt < maxRetries, LLMRetryPolicy.isRetryable(error) else { throw error }
        lastError = error
        try await Task.sleep(nanoseconds: delays[min(attempt, delays.count - 1)])
        attempt += 1
      }
    }
  }

  private enum PlanSendError: Error { case unauthorized }

  /// The store's answer in the polish catalog's words.
  private func planToken(
    _ read: () async throws -> ChatGPTPlanToken
  ) async throws -> ChatGPTPlanToken {
    do {
      return try await read()
    } catch let error as ChatGPTSessionError {
      throw LLMError.classified(Self.reason(for: error))
    }
  }

  static func reason(for error: ChatGPTSessionError) -> PolishFailureReason {
    switch error {
    case .signedOut, .planUseOff: return .chatGPTSignInNeeded
    case .signedOutByServer: return .chatGPTSignedOut
    case .storageUnreadable: return .chatGPTSessionUnreadable
    case .clientConfiguration: return .accessDenied
    case .serverError: return .providerServerError
    }
  }

  static func planBlock(for error: any Error) -> ChatGPTPlanBlock? {
    guard let llmError = error as? LLMError, case .classified(let reason) = llmError else {
      return nil
    }
    switch reason {
    case .planLimitReached: return .limitReached
    case .planNotEligible: return .notEligible
    default: return nil
    }
  }

  static func makePlanRequestBody(
    config: LLMProviderConfig, systemPrompt: String, text: String
  ) -> [String: Any] {
    var body: [String: Any] = [
      "model": config.model,
      "instructions": systemPrompt,
      "input": [["role": "user", "content": text]],
      "store": false,
      "stream": true,
    ]
    if case .effort(let value) = config.thinking {
      body["reasoning"] = ["effort": value]
    }
    return body
  }

  private func planSend(
    token: String, body: [String: Any], config: LLMProviderConfig, callNumber: Int
  ) async throws -> LLMResult {
    guard let url = URL(string: Self.responsesURL) else {
      throw LLMError.requestFailed("Invalid OpenAI URL")
    }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
    request.httpBody = try JSONSerialization.data(withJSONObject: body)

    let collector = LLMTaskMetricsCollector()
    var statusForLog = "plan_pending"
    defer {
      let line = LLMTaskMetricsCollector.format(
        provider: "openai", model: config.model, callNumber: callNumber,
        status: statusForLog, metrics: collector.metrics)
      Task { await AppLogger.shared.log(line + " auth=chatgpt_plan", level: .info, category: "LLM") }
    }
    let status: Int
    let lines: [String]
    do {
      (status, lines) = try await streamExecutor(request, collector) {
        PlanReplyReader.event($0)?.isTerminal == true
      }
    } catch {
      statusForLog = "plan_error:\(Self.shortError(error))"
      throw error
    }
    statusForLog = "plan_\(status)"
    guard status == 200 else {
      let text = lines.joined(separator: "\n")
      let code = PlanReplyReader.errorCode(inJSON: text)
      if let code { statusForLog += " code=\(code)" }
      if status == 401 { throw PlanSendError.unauthorized }
      throw LLMError.classified(Self.classifyPlan(status: status, code: code, body: text))
    }
    do {
      return LLMResult(polishedText: try PlanReplyReader.text(from: lines))
    } catch {
      statusForLog = "plan_error_after_200:\(Self.shortError(error))"
      if let block = error as? PlanReplyReader.EventFailure {
        if let code = block.code { statusForLog += " code=\(code)" }
        if block.code == "subscription_sharing_invalid_user" { throw PlanSendError.unauthorized }
        throw LLMError.classified(
          Self.classifyPlan(status: nil, code: block.code, body: ""))
      }
      throw error
    }
  }

  /// OpenAI's documented plan error codes first, then the status. `status` is nil for an error
  /// event inside a 200 stream.
  static func classifyPlan(status: Int?, code: String?, body: String) -> PolishFailureReason {
    switch code {
    case "subscription_sharing_usage_limit_exceeded"?: return .planLimitReached
    case "subscription_sharing_user_not_eligible"?: return .planNotEligible
    case "subscription_sharing_usage_unavailable"?, "subscription_sharing_user_unavailable"?,
      "server_error"?:
      return .providerServerError
    case "subscription_sharing_unsupported_capability"?: return .badRequest
    case "subscription_sharing_route_not_supported"?: return .accessDenied
    case "rate_limit_exceeded"?: return .rateLimited
    case "context_length_exceeded"?: return .inputTooLong
    case let code? where code.hasPrefix("chatpass_v2_"): return .accessDenied
    default: break
    }
    guard let status else { return .unknown }
    return status == 429 ? .rateLimited : classify(statusCode: status, bodyString: body)
  }

  /// The shared session, read line by line until the caller's last event or the end. A refused
  /// request's body comes back as lines too, for its error code.
  static let liveStream: StreamExecutor = { request, collector, isLast in
    let (bytes, response) = try await LLMNetworkSession.shared.session.bytes(
      for: request, delegate: collector)
    guard let http = response as? HTTPURLResponse else {
      throw LLMError.requestFailed("Invalid response")
    }
    var lines: [String] = []
    for try await line in bytes.lines {
      lines.append(line)
      if http.statusCode == 200, isLast(line) { break }
    }
    return (http.statusCode, lines)
  }
}

/// #5394: the Responses API event stream, reduced to its text or its failure.
enum PlanReplyReader {
  struct Event {
    let type: String
    let json: [String: Any]
    var isTerminal: Bool {
      ["response.completed", "response.incomplete", "response.failed", "error"].contains(type)
    }
  }

  struct EventFailure: Error, Equatable { let code: String? }

  static func event(_ line: String) -> Event? {
    guard line.hasPrefix("data:") else { return nil }
    let payload = line.dropFirst(5).drop { $0 == " " }
    guard
      let json = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
      let type = json["type"] as? String
    else { return nil }
    return Event(type: type, json: json)
  }

  /// The finished answer. Anything short of `response.completed` is a failure: an unfinished
  /// rewrite would silently lose the end of the dictation.
  static func text(from lines: [String]) throws -> String {
    var text = ""
    for event in lines.lazy.compactMap(event) {
      switch event.type {
      case "response.output_text.delta":
        text += event.json["delta"] as? String ?? ""
      case "response.completed":
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LLMError.emptyResponse }
        return trimmed
      case "response.incomplete":
        let response = event.json["response"] as? [String: Any]
        let reason = (response?["incomplete_details"] as? [String: Any])?["reason"] as? String
        throw LLMError.classified(reason == "content_filter" ? .contentBlocked : .outputTruncated)
      case "response.failed", "error":
        throw EventFailure(code: errorCode(in: event.json))
      default:
        continue
      }
    }
    throw LLMError.classified(.providerUnreachable)
  }

  static func errorCode(inJSON text: String) -> String? {
    guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    else { return nil }
    return errorCode(in: json)
  }

  /// `error.code` of a refused request, `response.error.code` of `response.failed`, or the
  /// top-level `code` of an `error` event.
  private static func errorCode(in json: [String: Any]) -> String? {
    let error =
      json["error"] as? [String: Any]
      ?? (json["response"] as? [String: Any])?["error"] as? [String: Any]
    return error?["code"] as? String ?? json["code"] as? String
  }
}
