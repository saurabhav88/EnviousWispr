import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprPipeline

/// #5393: a dictation cancelled with the shortcut while Escape Recovery is on keeps its text
/// for later, so nobody waits on it; it polishes at standard speed. The live text chain runs
/// this gate (`KernelDictationDriverFactory`) before every polish.
@MainActor
@Suite("An Escape-recovered take polishes at standard speed (#5393)", .tags(.productOutcome))
struct EscapeRecoveryFasterPolishTests {
  @Test("only an ordinary take keeps its Faster polish switch")
  func escapeRecoveryClearsTheSwitch() {
    let cases: [(FinalizationDisposition?, Bool)] = [
      (.ordinary, true), (nil, true),
      (.escapeRecovery(triggeredAt: .now), false),
      (.abandonedEscapeRecovery(triggeredAt: .now), false),
    ]
    for (disposition, kept) in cases {
      let step = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
      step.fasterPolish = true
      KernelDictationDriverFactory.polishAtStandardSpeedIfEscapeRecovery(
        step, disposition: disposition)
      #expect(step.fasterPolish == kept, "\(String(describing: disposition))")
    }
  }
}
