import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprServices

/// #4528 B3: every surface that recommends reads one policy (`SetupAdvice`).
///
/// **Product Outcome.** When this fails, a fresh install on a Mac without Apple Intelligence starts
/// with no AI polish (#1454), an existing user's polish engine changes on upgrade, Settings and
/// Transcribe a File disagree about which engine is "Recommended", or the language lock lands on a
/// language the engine cannot transcribe.
@MainActor
@Suite(.tags(.productOutcome))
struct SetupAdviceConsumerTests {
  private static func freshSuite() -> UserDefaults {
    let name = "ew.setup.advice.\(UUID().uuidString)"
    let defaults = TestDefaults.suite(name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
  }

  // MARK: - Fresh-install polish default (D1)

  @Test("a fresh install starts on the recommended polish provider")
  func freshInstallTakesTheRecommendation() {
    #expect(
      SettingsManager.defaultPolishProvider(
        providerKeyAbsent: true, everCompletedOnboarding: false, onboardingStateRaw: nil) == .egOne)
    #expect(SettingsManager(defaults: Self.freshSuite()).llmProvider == .egOne)
  }

  @Test(
    "an install that completed onboarding keeps the canonical default when no provider is stored")
  func completedInstallKeepsTheCanonicalDefault() {
    #expect(
      SettingsManager.defaultPolishProvider(
        providerKeyAbsent: true, everCompletedOnboarding: true, onboardingStateRaw: "completed")
        == .appleIntelligence)
    #expect(
      SettingsManager.defaultPolishProvider(
        providerKeyAbsent: true, everCompletedOnboarding: false, onboardingStateRaw: "completed")
        == .appleIntelligence)
    let suite = Self.freshSuite()
    suite.set(true, forKey: SettingsManager.onboardingEverCompletedKey)
    #expect(SettingsManager(defaults: suite).llmProvider == .appleIntelligence)
  }

  @Test("a stored provider is never replaced, including an explicit off and Apple Intelligence")
  func storedProvidersAreKept() {
    for stored in [LLMProvider.none, .appleIntelligence, .openAI, .s1Mini] {
      let suite = Self.freshSuite()
      suite.set(stored.rawValue, forKey: "llmProvider")
      #expect(SettingsManager(defaults: suite).llmProvider == stored, "\(stored) was replaced")
    }
  }

  /// #5076: 45 of 163 people who kept EG-1 in Setup (v2.6.1, 2026-11-19 to 11-29) were polishing
  /// on Apple Intelligence after their next launch, because the kept default was never stored.
  @Test("the engine kept in Setup survives the next launch")
  func keptSetupEngineSurvivesRelaunch() {
    let suite = Self.freshSuite()
    let firstRun = SettingsManager(defaults: suite)
    #expect(firstRun.llmProvider == .egOne)
    firstRun.onboardingState = .completed
    #expect(suite.string(forKey: "llmProvider") == LLMProvider.egOne.rawValue)
    #expect(SettingsManager(defaults: suite).llmProvider == .egOne, "relaunch lost the Setup pick")
  }

  /// #5076 boundary: an install that already finished onboarding once (a Diagnostics restart)
  /// keeps reading its default; re-completing must not turn that default into a stored choice.
  @Test("re-completing onboarding does not store an existing install's default")
  func recompletionDoesNotStoreTheDefault() {
    let suite = Self.freshSuite()
    suite.set(true, forKey: SettingsManager.onboardingEverCompletedKey)
    let settings = SettingsManager(defaults: suite)
    #expect(settings.llmProvider == .appleIntelligence)
    settings.onboardingState = .completed
    #expect(suite.object(forKey: "llmProvider") == nil)
  }

  @Test("an unreadable stored provider keeps the canonical default, not the fresh-install one")
  func unreadableStoredValueIsNotFresh() {
    let suite = Self.freshSuite()
    suite.set("a-provider-from-the-future", forKey: "llmProvider")
    #expect(SettingsManager(defaults: suite).llmProvider == .appleIntelligence)
  }

  /// D1 makes a fresh install's dictation default EG-1. That default must not count as "this user
  /// already used EG-1", or every new user would be seeded the full size (4.8 GB) on any Mac.
  @Test("a fresh install's EG-1 default does not count as prior EG-1 use")
  func freshDefaultIsNotPriorUse() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    #expect(settings.llmProvider == .egOne)
    settings.resolveEGOneSizeIfNeeded(hasEGOneInstallRecord: false, recommendation: .micro)
    #expect(settings.egOneSize == .micro, "the fresh default was read as an existing EG-1 user")
    let chosen = Self.freshSuite()
    chosen.set(LLMProvider.egOne.rawValue, forKey: "llmProvider")
    let existing = SettingsManager(defaults: chosen)
    existing.resolveEGOneSizeIfNeeded(hasEGOneInstallRecord: false, recommendation: .micro)
    #expect(existing.egOneSize == .full, "a stored EG-1 choice must still keep the full size")
  }

  // MARK: - One "Recommended" across surfaces

  @Test("the AI Polish list marks exactly the provider the recommender names")
  func recommendedPillFollowsTheRecommender() {
    let recommended = SetupAdvice.recommendedPolishProvider()
    #expect(PolishRailCatalog.all.filter(\.recommended).map(\.provider) == [recommended])
  }

  /// Transcribe a File's badges read the same calls; this pins what they return for the same
  /// inputs, using the engines' live language lists (`LanguageLockOptions.speechCapabilities`).
  @Test("the speech badge follows the language: Parakeet for English, Cohere for Japanese")
  func speechBadgeFollowsTheLanguage() {
    let english = SetupAdvice.recommendation(
      languageMode: .locked("en"), capabilities: LanguageLockOptions.speechCapabilities)
    let japanese = SetupAdvice.recommendation(
      languageMode: .locked("ja"), capabilities: LanguageLockOptions.speechCapabilities)
    #expect(english.speech == .parakeet)
    // The size follows this Mac's memory, so only the family is pinned here.
    #expect(japanese.speech.family == .cohere)
  }

  /// #2615: Parakeet drops the Greek final sigma, so advice points Greek away from Parakeet (to
  /// Cohere since #5414), while a saved Greek lock on Parakeet stays offered and honoured
  /// (existing users keep working unchanged).
  @Test("Greek is recommended Cohere, and a Greek lock on Parakeet stays honoured")
  func greekAdvicePointsAwayFromParakeetWithoutTouchingTheLock() throws {
    let greek = SetupAdvice.recommendation(
      languageMode: .locked("el"), capabilities: LanguageLockOptions.speechCapabilities)
    // The size follows this Mac's memory, so only the family is pinned here.
    #expect(greek.speech.family == .cohere)
    // Auto takes the language from the Mac: a 16 GB Greek Mac is pointed to Cohere Large too.
    let greekMac = MacProfile(
      memoryGiB: 16, chipName: nil, macOSMajor: 26, appleIntelligence: .unavailable,
      macLanguages: ["el-GR"], freeDiskBytes: nil)
    let auto = SetupRecommender.recommend(
      profile: greekMac, rules: try SetupRules.bundled(), languageMode: .auto,
      capabilities: LanguageLockOptions.speechCapabilities)
    #expect(auto.suggestedLanguage == "el")
    #expect(auto.speech == .cohereLarge)
    let parakeetLocks = LanguageLockOptions.lockableCodes(for: .parakeet)
    #expect(parakeetLocks?.contains("el") == true)
    #expect(LanguageLockOptions.isLockHonoured("el", in: parakeetLocks))
  }

  @Test("the recommended EG-1 size is one of the shipped sizes")
  func recommendedSizeIsShipped() {
    #expect(EGOneSize.allCases.contains(SetupAdvice.recommendedEGOneSize(languageMode: .auto)))
  }
}
