import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprAppKit

@Suite("EG-M upgrade card eligibility and action (#5748)", .tags(.productOutcome))
@MainActor
struct MeetingEGMUpgradeCardTests {
  private static let ram16GB: UInt64 = 16 * (1 << 30)
  private static let ram8GB: UInt64 = 8 * (1 << 30)

  @Test(
    "Card shows only for onboarded 16 GB+ Macs on Apple Intelligence with EG-M available and not dismissed"
  )
  func visibilityMatrix() {
    #expect(
      MeetingEGMUpgradeCard.shouldShow(
        onboardingComplete: true, provider: .appleIntelligence, physicalMemoryBytes: Self.ram16GB,
        egmAvailable: true, dismissed: false))
    #expect(
      !MeetingEGMUpgradeCard.shouldShow(
        onboardingComplete: false, provider: .appleIntelligence, physicalMemoryBytes: Self.ram16GB,
        egmAvailable: true, dismissed: false))
    #expect(
      !MeetingEGMUpgradeCard.shouldShow(
        onboardingComplete: true, provider: .egM, physicalMemoryBytes: Self.ram16GB,
        egmAvailable: true, dismissed: false))
    #expect(
      !MeetingEGMUpgradeCard.shouldShow(
        onboardingComplete: true, provider: .appleIntelligence, physicalMemoryBytes: Self.ram8GB,
        egmAvailable: true, dismissed: false))
    #expect(
      !MeetingEGMUpgradeCard.shouldShow(
        onboardingComplete: true, provider: .appleIntelligence, physicalMemoryBytes: Self.ram16GB,
        egmAvailable: false, dismissed: false))
    #expect(
      !MeetingEGMUpgradeCard.shouldShow(
        onboardingComplete: true, provider: .appleIntelligence, physicalMemoryBytes: Self.ram16GB,
        egmAvailable: true, dismissed: true))
  }

  @Test(
    "Refused manual download keeps Apple Intelligence selected; admitted model switches directly")
  func upgradeActionOrdersDownloadBeforeSwitch() throws {
    let suite = try #require(TestDefaults.suite("ew.tests.5748.egm.\(UUID().uuidString)"))
    let settings = SettingsManager(defaults: suite)
    settings.meetingOnboardingComplete = true
    settings.meetingSummaryLLMProvider = .appleIntelligence

    // Without a delivery home accepting the download, provider MUST stay Apple Intelligence.
    let refused = MeetingEGMUpgradeCard.performUpgrade(
      settings: settings, modelDelivery: nil, isAdmitted: false)
    #expect(!refused)
    #expect(settings.effectiveMeetingSummaryLLMProvider == .appleIntelligence)

    // Already-admitted EG-M switches immediately.
    let switched = MeetingEGMUpgradeCard.performUpgrade(
      settings: settings, modelDelivery: nil, isAdmitted: true)
    #expect(switched)
    #expect(settings.effectiveMeetingSummaryLLMProvider == .egM)

    // Dismiss persists across reloads.
    settings.dismissEGMUpgradeNudge()
    #expect(SettingsManager(defaults: suite).egmUpgradeNudgeDismissed)
  }
}
