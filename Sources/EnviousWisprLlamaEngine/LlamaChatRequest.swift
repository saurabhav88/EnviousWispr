import EnviousWisprCore
import EnviousWisprLLM
import Foundation

/// The chat-completions request a bundled model on `llama-server` is sent (#1271, #2649).
///
/// This was the request half of the EG-1 connector for the llama engine. EG-1 now runs on its
/// own engine with its own connector (#4473), and S1-mini is the one model that still sends
/// this request, so the builder lives here on its own: same wire format as before, no
/// keychain (the per-launch bearer token comes from the endpoint), temperature from the
/// caller's configuration.
enum LlamaChatRequest {
  /// Build the chat-completions body (#1710). Static and pure for fixture
  /// testing. The truncation policy depends on the computed cap; an
  /// uncapped request is an invariant breach and throws through the
  /// ordinary limb-failure path.
  static func makeBody(
    system: String, user: String, config: LLMProviderConfig
  ) throws -> [String: Any] {
    guard case .capped(let maxTokens) = config.outputTokens else {
      throw LLMError.requestFailed("Local polish requires an explicit output-token cap")
    }
    return [
      "model": config.model,
      "messages": [
        ["role": "system", "content": system],
        ["role": "user", "content": user],
      ],
      "max_tokens": maxTokens,
      "temperature": config.temperature,
    ]
  }
}
