import EnviousWisprModelDelivery

// MARK: - Automatic background download policy for EG-M (#4443)
//
// Pure, so every gate is a table test. A meeting is not a gate here: `ModelDeliveryHome`
// evaluates automatic EG-M download only while no meeting is active. There is no network gate
// (founder 2026-07-29, #1419).
struct EGMAutoFetchPolicy: Equatable, Sendable {
  struct Inputs: Equatable, Sendable {
    /// The EG-M delivery manifest is bundled in this build.
    var inThisBuild: Bool
    /// This Mac has at least 16 GB of physical memory required for EG-M.
    var supportedMac: Bool = true
    /// EnviousMeet onboarding/setup has been completed.
    var meetingSetUp: Bool
    /// The summary surface currently selects `.egM`.
    var summaryProviderIsEGM: Bool
    /// The `eg_m` delivery kill switch (`modelDelivery.eg_m.enabled`) is on.
    var killSwitchOn: Bool
    /// The user's Cancel or Remove, kept until an accepted Download / Try Again press.
    var declined: Bool
    /// An EG-M download or removal is already scheduled or running.
    var requestBusy: Bool
    var egmState: DeliveryState
  }

  enum Decision: Equatable, Sendable {
    case start
    case hold(Reason)

    enum Reason: String, Equatable, Sendable, CaseIterable {
      case notInThisBuild
      case unsupportedMac
      case setupIncomplete
      case providerNotEGM
      case killSwitchOff
      case declined
      case inFlight
      case alreadyAdmitted
    }
  }

  static func decide(_ inputs: Inputs) -> Decision {
    guard inputs.inThisBuild else { return .hold(.notInThisBuild) }
    guard inputs.supportedMac else { return .hold(.unsupportedMac) }
    guard inputs.meetingSetUp else { return .hold(.setupIncomplete) }
    guard inputs.summaryProviderIsEGM else { return .hold(.providerNotEGM) }
    guard inputs.killSwitchOn else { return .hold(.killSwitchOff) }
    guard !inputs.declined else { return .hold(.declined) }
    guard !inputs.requestBusy else { return .hold(.inFlight) }
    switch inputs.egmState {
    case .admitted: return .hold(.alreadyAdmitted)
    case .preparing, .downloading, .verifying: return .hold(.inFlight)
    case .cancelled: return .hold(.declined)
    case .notReady, .failed: return .start
    }
  }
}
