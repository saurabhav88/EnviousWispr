import EnviousWisprCore
import Foundation
import Testing
import os

@testable import EnviousWisprLLM

/// #5393 Faster polish: the OpenAI and Claude connectors ask for the provider's fast lane once,
/// within a time budget, and otherwise send the standard request. The text always arrives;
/// only the speed changes. Scripted transports; every test uses its own model id because the
/// refusal memo is process-wide.
@Suite("Faster polish connectors (#5393)", .tags(.productOutcome))
struct FastPolishConnectorTests {

  private struct Key: LegacyKeyFileStorage {
    func store(key: String, value: String) throws {}
    func retrieve(key: String) throws -> String { "sk-test-not-a-real-key" }
    func delete(key: String) throws {}
  }

  struct Reply: Sendable {
    let status: Int
    let body: String
    /// The fast lane never answers: the request waits until the budget cancels it.
    var hangs = false
  }

  /// Answers each request from `respond`; records the path and body of every request.
  private final class Transport: Sendable {
    private let sent = OSAllocatedUnfairLock<[(path: String, body: Data)]>(initialState: [])
    private let respond: @Sendable (_ path: String, _ body: [String: Any]) -> Reply

    init(_ respond: @escaping @Sendable (_ path: String, _ body: [String: Any]) -> Reply) {
      self.respond = respond
    }

    var paths: [String] { sent.withLock { $0.map(\.path) } }

    func body(_ index: Int) -> [String: Any] {
      let data = sent.withLock { $0[index].body }
      return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    func executor() -> @Sendable (URLRequest, LLMTaskMetricsCollector) async throws
      -> (Data, URLResponse)
    {
      { request, _ in
        let path = request.url?.path ?? ""
        let data = request.httpBody ?? Data()
        self.sent.withLock { $0.append((path, data)) }
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let reply = self.respond(path, body)
        if reply.hangs {
          // settle: a fast lane that never answers; only the budget's cancellation ends this.
          try await Task.sleep(for: .seconds(600))
        }
        await Task.yield()
        return (
          Data(reply.body.utf8),
          HTTPURLResponse(
            url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: nil)!
        )
      }
    }
  }

  private static func config(_ model: String, fast: Double?) -> LLMProviderConfig {
    LLMProviderConfig(
      model: model, apiKeyKeychainId: "test-key", outputTokens: .capped(512), temperature: 0,
      thinking: nil, fastAttempt: fast.map { FastAttempt(budgetSeconds: $0) })
  }

  private static func keychain() -> KeychainManager {
    KeychainManager(backend: .legacyFiles, legacyStore: Key())
  }

  // MARK: - OpenAI

  private static let chatReply = Reply(
    status: 200,
    body: #"{"choices":[{"message":{"content":"Standard."},"finish_reason":"stop"}]}"#)

  private static func responsesReply(tier: String, status: String = "completed") -> Reply {
    Reply(
      status: 200,
      body:
        #"{"status":"\#(status)","service_tier":"\#(tier)","output":[{"type":"message","content":[{"type":"output_text","text":"Fast."}]}]}"#
    )
  }

  private static let openAIRefusal = Reply(
    status: 400,
    body:
      #"{"error":{"type":"invalid_request_error","param":"service_tier","message":"Unsupported value."}}"#
  )

  private func openAI(_ model: String, fast: Double?, _ transport: Transport) async throws
    -> LLMResult
  {
    try await OpenAIConnector(
      keychainManager: Self.keychain(), cloudModelList: nil, requestExecutor: transport.executor()
    ).polish(
      text: "hello there", instructions: .default, config: Self.config(model, fast: fast),
      onToken: nil)
  }

  @Test("switch off: one standard request with no service tier")
  func openAIOff() async throws {
    let transport = Transport { _, _ in Self.chatReply }
    let result = try await openAI("gpt-off-\(UUID())", fast: nil, transport)
    #expect(result.polishedText == "Standard." && result.fastPolish == nil)
    #expect(transport.paths == ["/v1/chat/completions"])
    #expect(transport.body(0)["service_tier"] == nil)
  }

  @Test("served: one fast request; a fast or priority echo counts as served")
  func openAIServed() async throws {
    for tier in ["fast", "priority"] {
      let transport = Transport { _, _ in Self.responsesReply(tier: tier) }
      let result = try await openAI("gpt-served-\(UUID())", fast: 5, transport)
      #expect(result.polishedText == "Fast." && result.fastPolish == .served)
      #expect(transport.paths == ["/v1/responses"])
      #expect(transport.body(0)["service_tier"] as? String == "fast")
    }
  }

  @Test("a standard-tier echo keeps the fast reply's text and reports not served")
  func openAIDowngraded() async throws {
    let transport = Transport { _, _ in Self.responsesReply(tier: "default") }
    let result = try await openAI("gpt-down-\(UUID())", fast: 5, transport)
    #expect(result.polishedText == "Fast." && result.fastPolish == .notServed)
    #expect(transport.paths.count == 1)
  }

  @Test("a refusal falls back to the standard tier and is remembered for the model")
  func openAIRefusal() async throws {
    let model = "gpt-refused-\(UUID())"
    defer { FastModeRefusals.reset(.openAI, model: model) }
    let transport = Transport { path, _ in
      path == "/v1/responses" ? Self.openAIRefusal : Self.chatReply
    }
    let first = try await openAI(model, fast: 5, transport)
    #expect(first.polishedText == "Standard." && first.fastPolish == .refused)
    let second = try await openAI(model, fast: 5, transport)
    #expect(second.polishedText == "Standard." && second.fastPolish == .refused)
    #expect(
      transport.paths == ["/v1/responses", "/v1/chat/completions", "/v1/chat/completions"])
    #expect(transport.body(1)["service_tier"] as? String == "default")
    #expect(transport.body(2)["service_tier"] as? String == "default")
  }

  @Test("a cut-off fast reply or a fast lane slower than the budget falls back to standard")
  func openAIFallbacks() async throws {
    let cutOff = Transport { path, _ in
      path == "/v1/responses"
        ? Self.responsesReply(tier: "fast", status: "incomplete") : Self.chatReply
    }
    let truncated = try await openAI("gpt-cut-\(UUID())", fast: 5, cutOff)
    #expect(truncated.polishedText == "Standard." && truncated.fastPolish == .notServed)

    let slow = Transport { path, _ in
      var reply = path == "/v1/responses" ? Self.responsesReply(tier: "fast") : Self.chatReply
      reply.hangs = path == "/v1/responses"
      return reply
    }
    let late = try await openAI("gpt-slow-\(UUID())", fast: 0.2, slow)
    #expect(late.polishedText == "Standard." && late.fastPolish == .notServed)
    #expect(slow.paths == ["/v1/responses", "/v1/chat/completions"])
  }

  @Test("a rate limit on the fast lane falls back to standard and is not remembered as a refusal")
  func openAIRateLimited() async throws {
    let model = "gpt-busy-\(UUID())"
    let transport = Transport { path, _ in
      path == "/v1/responses" ? Reply(status: 429, body: #"{"error":{"type":"rate_limit"}}"#)
        : Self.chatReply
    }
    let result = try await openAI(model, fast: 5, transport)
    #expect(result.polishedText == "Standard." && result.fastPolish == .notServed)
    #expect(FastModeRefusals.contains(.openAI, model: model) == false)
  }

  @Test("cancelling the dictation during the fast lane sends no standard request")
  func openAICancelled() async throws {
    let transport = Transport { _, _ in
      var reply = Self.responsesReply(tier: "fast")
      reply.hangs = true
      return reply
    }
    let polish = Task { try await openAI("gpt-cancel-\(UUID())", fast: 30, transport) }
    // Cancel once the fast request is on the wire, observed through the transport's record.
    while transport.paths.isEmpty { await Task.yield() }
    polish.cancel()
    _ = await polish.result
    #expect(transport.paths == ["/v1/responses"])
  }

  // MARK: - Claude

  private func claude(_ model: String, _ transport: Transport) async throws -> LLMResult {
    try await ClaudeConnector(
      keychainManager: Self.keychain(), cloudModelList: nil, requestExecutor: transport.executor()
    ).polish(
      text: "hello there", instructions: .default, config: Self.config(model, fast: 5),
      onToken: nil)
  }

  private static func claudeReply(speed: String?) -> Reply {
    let usage = speed.map { #","speed":"\#($0)""# } ?? ""
    return Reply(
      status: 200,
      body:
        #"{"content":[{"type":"text","text":"Claude."}],"stop_reason":"end_turn","usage":{"input_tokens":9,"output_tokens":2\#(usage)}}"#
    )
  }

  @Test("Claude: speed fast is asked once; a fast usage echo counts as served")
  func claudeServed() async throws {
    let transport = Transport { _, _ in Self.claudeReply(speed: "fast") }
    let result = try await claude("claude-served-\(UUID())", transport)
    #expect(result.polishedText == "Claude." && result.fastPolish == .served)
    #expect(transport.paths.count == 1)
    #expect(transport.body(0)["speed"] as? String == "fast")
  }

  @Test("Claude: a speed refusal falls back without the speed field and is remembered")
  func claudeRefusal() async throws {
    let model = "claude-refused-\(UUID())"
    defer { FastModeRefusals.reset(.claude, model: model) }
    let refusal = Reply(
      status: 400,
      body:
        #"{"type":"error","error":{"type":"invalid_request_error","message":"'\#(model)' does not support the `speed` parameter."}}"#
    )
    let transport = Transport { _, body in
      body["speed"] == nil ? Self.claudeReply(speed: nil) : refusal
    }
    let first = try await claude(model, transport)
    let second = try await claude(model, transport)
    #expect(first.fastPolish == .refused && second.fastPolish == .refused)
    #expect(second.polishedText == "Claude.")
    #expect(
      (0..<3).map { transport.body($0)["speed"] as? String } == ["fast", nil, nil])
  }
}
