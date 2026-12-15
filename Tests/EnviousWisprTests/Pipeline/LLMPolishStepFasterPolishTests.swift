import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprPipeline

/// #5393: the polish step asks for the fast lane only when the take's switch is on AND the
/// cloud model list marks the model fast, and it carries the connector's outcome to the take.
@MainActor
@Suite("LLMPolishStep Faster polish (#5393)", .tags(.productOutcome))
struct LLMPolishStepFasterPolishTests {

  private final class ConfigCapture: @unchecked Sendable {
    var config: LLMProviderConfig?
  }

  private struct CapturingPolisher: TranscriptPolisher {
    let capture: ConfigCapture
    let outcome: FastPolishOutcome?
    func polish(
      text: String, instructions: PolishInstructions, config: LLMProviderConfig,
      onToken: (@Sendable (String) -> Void)?
    ) async throws -> LLMResult {
      capture.config = config
      return LLMResult(
        polishedText: LLMPolishStepFasterPolishTests.polished,
        fastPolish: config.fastAttempt == nil ? nil : outcome)
    }
  }

  // Long enough to clear the short-transcript short-circuit and pass the
  // similar-length polish validator.
  nonisolated static let spoken = "so um i need to send the quarterly report to sarah by friday morning"
  nonisolated static let polished = "So I need to send the quarterly report to Sarah by Friday morning."

  /// One OpenAI row marked fast, one not, and a Claude row marked fast.
  static let list: CloudModelList = {
    let openAI =
      #""request":{"openAIEffort":"none","temperature":"omit"},"supportsChatCompletions":true,"allowsFileBatch":false"#
    let json = """
      {"schema":2,"updated":"2026-12-14","models":[\
      {"provider":"openAI","id":"gpt-fast","recommended":false,"hidden":false,\(openAI),"fastMode":true},\
      {"provider":"openAI","id":"gpt-plain","recommended":false,"hidden":false,\(openAI)},\
      {"provider":"claude","id":"claude-fast","recommended":false,"hidden":false,\
      "request":{"claudeShape":"thinkingDisabled"},"supportsChatCompletions":false,\
      "allowsFileBatch":false,"fastMode":true}]}
      """
    return try! CloudModelList.validated(from: Data(json.utf8)).get()
  }()

  private func run(
    provider: LLMProvider, model: String, fasterPolish: Bool, list: CloudModelList? = Self.list,
    outcome: FastPolishOutcome? = .served, auth: OpenAIAuthMode = .apiKey
  ) async throws -> (config: LLMProviderConfig, context: TextProcessingContext) {
    let step = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    step.setPolish(provider: provider)
    step.llmModel = model
    step.cloudModelList = list
    step.fasterPolish = fasterPolish
    step.openAIAuth = auth
    let capture = ConfigCapture()
    step.makePolisher = { _, _, _, _ in CapturingPolisher(capture: capture, outcome: outcome) }
    let context = try await step.process(TextProcessingContext(text: Self.spoken, language: nil))
    return (try #require(capture.config), context)
  }

  @Test("switch on and a listed fast model: the request carries a fast attempt")
  func fastModelAsks() async throws {
    let openAI = try await run(provider: .openAI, model: "gpt-fast", fasterPolish: true)
    let attempt = try #require(openAI.config.fastAttempt)
    #expect(attempt.budgetSeconds > 0)
    #expect(openAI.context.polishFastOutcome == .served)
    let claude = try await run(
      provider: .claude, model: "claude-fast", fasterPolish: true, outcome: .refused)
    #expect(claude.config.fastAttempt != nil)
    #expect(claude.context.polishFastOutcome == .refused)
  }

  @Test("switch off, a model without fast mode, or no list: a standard request only")
  func standardOtherwise() async throws {
    let off = try await run(provider: .openAI, model: "gpt-fast", fasterPolish: false)
    #expect(off.config.fastAttempt == nil)
    #expect(off.context.polishFastOutcome == nil)
    let plain = try await run(provider: .openAI, model: "gpt-plain", fasterPolish: true)
    #expect(plain.config.fastAttempt == nil)
    let unlisted = try await run(
      provider: .openAI, model: "gpt-fast", fasterPolish: true, list: nil)
    #expect(unlisted.config.fastAttempt == nil)
  }

  // #5394: a take on the ChatGPT plan would be billed to the API key, or refused for the fast lane.
  @Test("on ChatGPT plan the request names no API key and no fast attempt; Claude is untouched")
  func chatGPTPlanRequest() async throws {
    let plan = try await run(
      provider: .openAI, model: "gpt-fast", fasterPolish: true, auth: .chatGPTPlan)
    #expect(plan.config.openAIAuth == .chatGPTPlan)
    #expect(plan.config.apiKeyKeychainId == nil)
    #expect(plan.config.fastAttempt == nil)
    #expect(plan.context.polishOpenAIAuth == .chatGPTPlan)
    let key = try await run(provider: .openAI, model: "gpt-fast", fasterPolish: true)
    #expect(key.config.apiKeyKeychainId == KeychainManager.openAIKeyID)
    #expect(key.context.polishOpenAIAuth == .apiKey)
    let claude = try await run(
      provider: .claude, model: "claude-fast", fasterPolish: true, auth: .chatGPTPlan)
    #expect(claude.config.openAIAuth == .apiKey)
    #expect(claude.config.fastAttempt != nil)
    #expect(claude.context.polishOpenAIAuth == nil)
  }

  @Test("the fast attempt gets one third of the polish budget")
  func budgetIsAThird() {
    #expect(LLMPolishStep.fastAttemptBudgetSeconds(.seconds(9)) == 3)
    #expect(LLMPolishStep.fastAttemptBudgetSeconds(.milliseconds(1500)) == 0.5)
  }
}
