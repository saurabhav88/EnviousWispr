import EnviousWisprCore
import Foundation
import Testing

/// #5407. When this fails, the user sees a wrong or raw AI model name in a menu, History or a notice.
@Suite("Model display names (#5407)", .tags(.productOutcome))
struct ModelDisplayNameTests {
  @Test(
    "each id shape reads as its model's name",
    arguments: [
      ("gpt-6-luna", LLMProvider.openAI, "GPT-6 Luna"),
      ("gpt-4o-mini", .openAI, "GPT-4o mini"),
      ("gpt-6-astra-healthcare", .openAI, "GPT-6 Astra Healthcare"),
      ("gpt-4o-2024-08-06", .openAI, "GPT-4o (2024-08-06)"),
      ("gpt-live-1.1", .openAI, "GPT Live 1.1"),
      ("o4-mini", .openAI, "o4 mini"),
      ("chatgpt-4o-latest", .openAI, "chatgpt-4o-latest"),
      ("claude-opus-5-5", .claude, "Claude Opus 5.5"),
      ("claude-haiku-4-5-20251001", .claude, "Claude Haiku 4.5"),
      ("gemini-3.1-flash-lite", .gemini, "Gemini 3.1 Flash Lite"),
      ("gemini-2.5-flash-preview-05-20", .gemini, "Gemini 2.5 Flash Preview 05 20"),
      ("s1-mini", .s1Mini, "S1-mini"),
      ("eg-m", .egM, "EG-M"),
      ("apple-intelligence", .appleIntelligence, "Apple Intelligence"),
      ("gpt-oss", .ollama, "gpt-oss"),
      ("gpt-oss-120b", .ollama, "gpt-oss-120b"),
      ("gemini-3-flash", .ollama, "gemini-3-flash"),
    ])
  func names(id: String, provider: LLMProvider, expected: String) {
    #expect(ModelDisplayName.name(for: id, provider: provider) == expected)
  }

  @Test("with no recorded provider the id decides; a tagged Ollama name stays exact")
  func unknownProvider() {
    #expect(ModelDisplayName.name(for: "eg-1", provider: nil) == "EG-1")
    #expect(ModelDisplayName.name(for: "gpt-6-luna", provider: nil) == "GPT-6 Luna")
    #expect(ModelDisplayName.name(for: "gemini-3-flash:cloud", provider: nil) == "gemini-3-flash:cloud")
  }

  @Test("no two models of the shipped cloud list share a name")
  func shippedListNamesAreDistinct() throws {
    struct List: Decodable {
      struct Row: Decodable { let provider: String, id: String }
      let models: [Row]
    }
    let rows = try JSONDecoder().decode(
      List.self,
      from: Data(
        contentsOf: RepoRoot.sourceURL("Sources/EnviousWispr/Resources/cloud-models-v2.json"))
    ).models
    let names = try rows.map {
      ModelDisplayName.name(for: $0.id, provider: try #require(LLMProvider(rawValue: $0.provider)))
    }
    #expect(!names.isEmpty)
    #expect(Set(names).count == names.count)
  }
}
