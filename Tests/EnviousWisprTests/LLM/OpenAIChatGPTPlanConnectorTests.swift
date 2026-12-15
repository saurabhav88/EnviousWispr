import EnviousWisprCore
import Foundation
import Testing
import os

@testable import EnviousWisprLLM

/// #5394: polish on the ChatGPT plan. When it is wrong, the person's text is cut short, their API
/// key is billed, or the plan keeps getting requests OpenAI told us to stop.
@Suite("OpenAI polish on a ChatGPT plan (#5394)", .tags(.productOutcome))
struct OpenAIChatGPTPlanConnectorTests {
  /// Plan mode must never read an API key.
  private struct NoKey: LegacyKeyFileStorage {
    func store(key: String, value: String) throws {}
    func retrieve(key: String) throws -> String {
      Issue.record("plan polish read an API key")
      return "sk-test-not-a-real-key"
    }
    func delete(key: String) throws {}
  }

  private final class Plan: Sendable {
    private let state: OSAllocatedUnfairLock<(answers: [(Int, [String])], sent: [URLRequest])>
    init(_ answers: [(Int, [String])]) { state = .init(initialState: (answers, [])) }
    var sent: [URLRequest] { state.withLock { $0.sent } }
    func answer(_ request: URLRequest) -> (Int, [String]) {
      state.withLock {
        $0.sent.append(request)
        return $0.answers.count > 1 ? $0.answers.removeFirst() : $0.answers[0]
      }
    }
  }

  private static let done = (
    200,
    [
      "event: response.output_text.delta",
      #"data: {"type":"response.output_text.delta","delta":"Hello, "}"#, "",
      #"data: {"type":"response.output_text.delta","delta":"world."}"#,
      #"data: {"type":"response.completed","response":{}}"#,
    ]
  )

  private static func refusal(_ status: Int, _ code: String) -> (Int, [String]) {
    (status, [#"{"error":{"code":"\#(code)"}}"#])
  }

  private static func session(
    refreshAnswer: (Int, String) = (
      200, #"{"access_token":"access-2","refresh_token":"refresh-2","expires_in":3600}"#
    )
  ) async throws -> ChatGPTSessionStore {
    let server = ChatGPTSessionStoreTests.Server([refreshAnswer])
    let store = ChatGPTSessionStore(
      storage: MemoryChatGPTStorage(), send: { try await server.send($0) })
    try await store.activate(
      identity: ChatGPTIdentity(sub: "user-1", email: nil), clientID: "client-1",
      tokens: ChatGPTTokenSet(
        accessToken: "access-1", refreshToken: "refresh-1", idToken: nil,
        expiresAt: .distantFuture, scopes: [ChatGPTAuth.planScope]))
    return store
  }

  private static func polish(
    _ plan: Plan, _ session: ChatGPTSessionStore,
    whileWaiting: @escaping @Sendable () async throws -> Void = {}
  ) async throws -> LLMResult {
    let connector = OpenAIConnector(
      keychainManager: KeychainManager(backend: .legacyFiles, legacyStore: NoKey()),
      cloudModelList: nil,
      requestExecutor: { _, _ in
        Issue.record("plan polish used the API key request")
        throw URLError(.cancelled)
      },
      streamExecutor: { request, _, _ in
        try await whileWaiting()
        return plan.answer(request)
      }, chatGPTSession: session)
    return try await connector.polish(
      text: "hello world", instructions: PolishInstructions(systemPrompt: "Fix it."),
      config: LLMProviderConfig(
        model: "gpt-6-luna", apiKeyKeychainId: nil, outputTokens: .capped(512), temperature: 0,
        thinking: .effort("low"), maxRetries: 0, openAIAuth: .chatGPTPlan),
      onToken: nil)
  }

  @Test("sends only what the plan allows, with the session's token, and returns the whole text")
  func request() async throws {
    let plan = Plan([Self.done])
    let result = try await Self.polish(plan, try await Self.session())
    #expect(result.polishedText == "Hello, world.")
    let request = try #require(plan.sent.first)
    #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer access-1")
    let sent = try JSONSerialization.jsonObject(with: try #require(request.httpBody))
    let expected: NSDictionary = [
      "model": "gpt-6-luna", "instructions": "Fix it.",
      "input": [["role": "user", "content": "hello world"]], "store": false, "stream": true,
      "reasoning": ["effort": "low"],
    ]
    #expect(sent as? NSDictionary == expected)
  }

  @Test(
    "an answer that stops early is never pasted as if it were complete",
    arguments: [
      (#"data: {"type":"response.incomplete","response":{}}"#, PolishFailureReason.outputTruncated),
      ("", .providerUnreachable),
      (#"data: {"type":"response.failed","response":{"error":{"code":"server_error"}}}"#,
        .providerServerError),
    ])
  func unfinished(last: String, reason: PolishFailureReason) async throws {
    let plan = Plan([(200, Array(Self.done.1.dropLast()) + [last])])
    let session = try await Self.session()
    let error = await #expect(throws: LLMError.self) { try await Self.polish(plan, session) }
    #expect(error.map { PolishFailureReason.from($0) } == reason)
  }

  @Test(
    "OpenAI's plan answers get their own meaning",
    arguments: [
      (503, "subscription_sharing_usage_unavailable", PolishFailureReason.providerServerError),
      (503, "subscription_sharing_user_unavailable", .providerServerError),
      (400, "subscription_sharing_unsupported_capability", .badRequest),
      (403, "subscription_sharing_route_not_supported", .accessDenied),
      (403, "chatpass_v2_blocked", .accessDenied),
      (429, "something_else", .rateLimited),
    ])
  func errorTable(status: Int, code: String, reason: PolishFailureReason) async throws {
    let plan = Plan([Self.refusal(status, code)])
    let session = try await Self.session()
    let error = await #expect(throws: LLMError.self) { try await Self.polish(plan, session) }
    #expect(error.map { PolishFailureReason.from($0) } == reason)
  }

  @Test(
    "a used-up or refused plan gets no more requests until the person tries again",
    arguments: [
      (429, "subscription_sharing_usage_limit_exceeded", PolishFailureReason.planLimitReached),
      (403, "subscription_sharing_user_not_eligible", .planNotEligible),
    ])
  func block(status: Int, code: String, reason: PolishFailureReason) async throws {
    let plan = Plan([Self.refusal(status, code), Self.done])
    let session = try await Self.session()
    for _ in 0..<2 {
      let error = await #expect(throws: LLMError.self) { try await Self.polish(plan, session) }
      #expect(error.map { PolishFailureReason.from($0) } == reason)
    }
    #expect(plan.sent.count == 1)
    await session.clearBlock()
    #expect(try await Self.polish(plan, session).polishedText == "Hello, world.")
  }

  @Test("a late refusal for the account before never blocks the account in use now")
  func lateRefusal() async throws {
    let plan = Plan([Self.refusal(429, "subscription_sharing_usage_limit_exceeded"), Self.done])
    let session = try await Self.session()
    await #expect(throws: LLMError.self) {
      try await Self.polish(plan, session) {
        try await session.activate(
          identity: ChatGPTIdentity(sub: "user-2", email: nil), clientID: "client-2",
          tokens: ChatGPTTokenSet(
            accessToken: "other-1", refreshToken: "other-refresh", idToken: nil,
            expiresAt: .distantFuture, scopes: [ChatGPTAuth.planScope]))
      }
    }
    #expect(await session.planBlock() == nil)
    #expect(try await Self.polish(plan, session).polishedText == "Hello, world.")
  }

  @Test("a refused token is refreshed once and the polish still arrives")
  func refreshAndResend() async throws {
    let plan = Plan([(401, []), Self.done])
    let result = try await Self.polish(plan, try await Self.session())
    #expect(result.polishedText == "Hello, world.")
    #expect(
      plan.sent.map { $0.value(forHTTPHeaderField: "Authorization") }
        == ["Bearer access-1", "Bearer access-2"])
  }

  @Test("a token refused twice fails without signing the person out")
  func refusedTwice() async throws {
    let plan = Plan([(401, [])])
    let session = try await Self.session()
    let error = await #expect(throws: LLMError.self) { try await Self.polish(plan, session) }
    #expect(error.map { PolishFailureReason.from($0) } == .accessDenied)
    #expect(plan.sent.count == 2)
    #expect(await session.status() == .signedIn(email: nil, planUse: true, block: nil))
  }

  @Test("with no sign-in, or one OpenAI ended, nothing is sent")
  func noSession() async throws {
    let plan = Plan([(401, [])])
    let empty = ChatGPTSessionStore(storage: MemoryChatGPTStorage())
    var error = await #expect(throws: LLMError.self) { try await Self.polish(plan, empty) }
    #expect(error.map { PolishFailureReason.from($0) } == .chatGPTSignInNeeded)
    #expect(plan.sent.isEmpty)

    let ended = try await Self.session(refreshAnswer: (400, #"{"error":"invalid_grant"}"#))
    error = await #expect(throws: LLMError.self) { try await Self.polish(plan, ended) }
    #expect(error.map { PolishFailureReason.from($0) } == .chatGPTSignedOut)
  }

  @Test("the plan's models: only the listed ones, in order, with a fast small default")
  func models() {
    let body = """
      {"models":[{"slug":"gpt-6-sol","display_name":"GPT-6 Sol","visibility":"list"},
      {"slug":"internal","display_name":"Internal","visibility":"hide"},
      {"slug":"gpt-6-luna","display_name":"GPT-6 Luna","visibility":"list"}]}
      """
    let models = ChatGPTPlanModels.models(from: Data(body.utf8), list: nil)
    #expect(models.map(\.id) == ["gpt-6-sol", "gpt-6-luna"])
    #expect(models.map(\.displayName) == ["GPT-6 Sol", "GPT-6 Luna"])
    #expect(ChatGPTPlanModels.defaultModel(in: models) == "gpt-6-luna")
    #expect(ChatGPTPlanModels.defaultModel(in: Array(models.prefix(1))) == "gpt-6-sol")
  }
}
