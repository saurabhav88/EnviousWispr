import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #3972 R34, R48: the EnviousMeet page says where the text of a summary goes, for every kind
/// of engine. These sentences are privacy claims. (#4287 moved the engine choice to the
/// Summaries tab; `MeetingSummariesTabTests` covers that tab.)
@MainActor
@Suite("EnviousMeet page summary copy (#3972)", .tags(.productOutcome))
struct MeetingsPageSummaryCopyTests {
  @Test("the help and footnote say where the text goes for every kind of provider")
  func privacyCopy() {
    let help = String(localized: MeetingsCopy.writeSummaryHelp)
    for claim in [
      "your name, any role or company you entered",
      "it can come from the invite or your Mac account",
      "If you choose OpenAI, it receives this information through your ChatGPT plan or API key",
      "If you choose Gemini or Claude, that service receives it through your API key",
      "Ollama hosted model sends it to Ollama's servers",
      "EG-M, Apple Intelligence and Ollama models on this Mac keep it on your Mac",
    ] { #expect(help.contains(claim)) }
    #expect(!help.contains("under your key"))
    #expect(help.contains("does not stop a summary that has already started"))
    #expect(help.contains("any meeting that has a transcript"))
    // #4287: summaries no longer use AI Polish's engine, so the copy must not say they do.
    #expect(help.contains("summary engine on this tab"))
    #expect(!help.contains("AI Polish"))
    #expect(!String(localized: MeetingsCopy.writeSummaryShort).contains("AI Polish"))
  }
}
