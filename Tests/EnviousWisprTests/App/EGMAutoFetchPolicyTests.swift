import EnviousWisprModelDelivery
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #4443: when these fail, EG-M automatic background download starts after user Cancel/Remove,
/// when another provider is chosen, when EnviousMeet is not set up, or fails to start automatically
/// for an `.egM` summary configuration.
@Suite("EG-M automatic background download policy (#4443)", .tags(.productOutcome))
struct EGMAutoFetchPolicyTests {
  private static func inputs(_ state: DeliveryState = .notReady) -> EGMAutoFetchPolicy.Inputs {
    EGMAutoFetchPolicy.Inputs(
      inThisBuild: true,
      meetingSetUp: true,
      summaryProviderIsEGM: true,
      killSwitchOn: true,
      declined: false,
      requestBusy: false,
      egmState: state)
  }

  @Test(
    "starts only when set up, provider is EG-M, switch is on, not declined, and missing or failed")
  func startsWhenMissingOrFailed() {
    #expect(EGMAutoFetchPolicy.decide(Self.inputs(.notReady)) == .start)
    #expect(
      EGMAutoFetchPolicy.decide(
        Self.inputs(.failed(.init(reason: .sourceUnreachable, detail: "offline"))))
        == .start)
  }

  @Test("holds with the exact reason across every gate")
  func holdsAcrossEveryGate() {
    var notInBuild = Self.inputs()
    notInBuild.inThisBuild = false
    #expect(EGMAutoFetchPolicy.decide(notInBuild) == .hold(.notInThisBuild))

    var unsupported = Self.inputs()
    unsupported.supportedMac = false
    #expect(EGMAutoFetchPolicy.decide(unsupported) == .hold(.unsupportedMac))

    var incomplete = Self.inputs()
    incomplete.meetingSetUp = false
    #expect(EGMAutoFetchPolicy.decide(incomplete) == .hold(.setupIncomplete))

    var otherProvider = Self.inputs()
    otherProvider.summaryProviderIsEGM = false
    #expect(EGMAutoFetchPolicy.decide(otherProvider) == .hold(.providerNotEGM))

    var switchOff = Self.inputs()
    switchOff.killSwitchOn = false
    #expect(EGMAutoFetchPolicy.decide(switchOff) == .hold(.killSwitchOff))

    var declined = Self.inputs()
    declined.declined = true
    #expect(EGMAutoFetchPolicy.decide(declined) == .hold(.declined))

    var busy = Self.inputs()
    busy.requestBusy = true
    #expect(EGMAutoFetchPolicy.decide(busy) == .hold(.inFlight))

    #expect(EGMAutoFetchPolicy.decide(Self.inputs(.admitted)) == .hold(.alreadyAdmitted))
    #expect(
      EGMAutoFetchPolicy.decide(
        Self.inputs(.downloading(fractionCompleted: 0.3, bytesWritten: 3, totalBytes: 10)))
        == .hold(.inFlight))
    #expect(EGMAutoFetchPolicy.decide(Self.inputs(.cancelled(resumable: true))) == .hold(.declined))
  }
}
