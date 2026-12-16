import EnviousWisprCore
import Testing

/// #5414 §3.1: the model a user picks, and the engine family that runs it.
@Suite("SpeechModelID", .tags(.driftGuard))
struct SpeechModelIDTests {

  @Test("pull request 2 adds exactly the two existing models")
  func twoModelsToday() {
    #expect(SpeechModelID.allCases == [.parakeet, .whisper])
  }

  @Test("each model names the family that runs it")
  func familyPerModel() {
    #expect(SpeechModelID.parakeet.family == .parakeet)
    #expect(SpeechModelID.whisper.family == .whisper)
  }

  /// The raw values match today's `selectedBackend` values, so a later change that stores the
  /// model ID in that key reads every existing setting unchanged.
  @Test("raw values match the stored family values")
  func rawValuesMatchStoredFamilies() {
    for model in SpeechModelID.allCases {
      #expect(model.rawValue == model.family.rawValue)
      #expect(ASRBackendType(rawValue: model.rawValue) == model.family)
    }
  }

  @Test("families lists each family once, in model order")
  func familiesAreUniqueAndOrdered() {
    #expect(SpeechModelID.families == [.parakeet, .whisper])
    #expect(Set(SpeechModelID.families).count == SpeechModelID.families.count)
  }
}
