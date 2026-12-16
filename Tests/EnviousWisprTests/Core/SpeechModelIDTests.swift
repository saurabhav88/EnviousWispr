import EnviousWisprCore
import Testing

/// #5414 §3.1: the model a user picks, and the engine family that runs it.
@Suite("SpeechModelID", .tags(.driftGuard))
struct SpeechModelIDTests {

  @Test("every model names the family that runs it")
  func familyPerModel() {
    #expect(SpeechModelID.allCases == [.parakeet, .whisper, .cohereLarge, .cohereSmall])
    #expect(SpeechModelID.allCases.map(\.family) == [.parakeet, .whisper, .cohere, .cohere])
  }

  @Test(
    "stored choices read back: model IDs, the family names of older builds, nothing else",
    arguments: [
      ("parakeet", SpeechModelID.parakeet), ("whisper", .whisper), ("whisperKit", .whisper),
      ("cohere-large", .cohereLarge), ("cohere-small", .cohereSmall), ("cohere", nil),
      ("cohere-medium", nil), ("", nil),
    ] as [(String, SpeechModelID?)])
  func storedValues(stored: String, expected: SpeechModelID?) {
    #expect(SpeechModelID(stored: stored) == expected)
  }

  @Test("families lists each family once, in model order")
  func familiesAreUniqueAndOrdered() {
    #expect(SpeechModelID.families == [.parakeet, .whisper, .cohere])
    #expect(Set(SpeechModelID.families).count == SpeechModelID.families.count)
  }
}
