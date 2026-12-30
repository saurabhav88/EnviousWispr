import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprModelDelivery
import EnviousWisprServices
import SwiftUI

/// Dismissible, opt-in invitation for 16 GB+ Macs still on Apple Intelligence for meeting
/// summaries (#5748). Zero automatic download or silent provider switch: switching happens
/// immediately only when EG-M is already downloaded, or after manual delivery accepts the request.
struct MeetingEGMUpgradeCard: View {
  var physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
  @Environment(SettingsManager.self) private var settings
  @Environment(ModelDeliveryHome.self) private var modelDelivery: ModelDeliveryHome?
  @Environment(NavigationCoordinator.self) private var navigation
  @State private var downloadRefused = false

  static func shouldShow(
    onboardingComplete: Bool,
    provider: LLMProvider,
    physicalMemoryBytes: UInt64,
    egmAvailable: Bool,
    dismissed: Bool
  ) -> Bool {
    onboardingComplete
      && provider == .appleIntelligence
      && LLMProvider.isEGMSupported(physicalMemoryBytes: physicalMemoryBytes)
      && egmAvailable
      && !dismissed
  }

  static func shouldShow(
    settings: SettingsManager,
    modelDelivery: ModelDeliveryHome?,
    physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
  ) -> Bool {
    shouldShow(
      onboardingComplete: settings.meetingOnboardingComplete,
      provider: settings.effectiveMeetingSummaryLLMProvider,
      physicalMemoryBytes: physicalMemoryBytes,
      egmAvailable: modelDelivery?.egmHandle?.isEnabled() ?? false,
      dismissed: settings.egmUpgradeNudgeDismissed)
  }

  /// Single action owner across History, Meeting Detail, and Summaries.
  /// Returns true when the summary engine switched to EG-M.
  @MainActor
  static func performUpgrade(
    settings: SettingsManager,
    modelDelivery: ModelDeliveryHome?,
    isAdmitted: Bool
  ) -> Bool {
    if isAdmitted {
      PolishSettings.setProvider(.egM, on: .meetingSummary, in: settings)
      return true
    }
    guard modelDelivery?.startEGMDownload(automatic: false) == true else {
      return false
    }
    PolishSettings.setProvider(.egM, on: .meetingSummary, in: settings)
    return true
  }

  var body: some View {
    let isAdmitted = modelDelivery?.egmState == .admitted
    if Self.shouldShow(
      settings: settings, modelDelivery: modelDelivery,
      physicalMemoryBytes: physicalMemoryBytes)
    {
      HStack(alignment: .top, spacing: DesignSpacing.lg) {
        Image(systemName: "sparkles")
          .foregroundStyle(.stAccent)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: DesignSpacing.sm) {
          Text(
            "More reliable summaries for long meetings",
            comment: "EnviousMeet EG-M upgrade card: title."
          )
          .font(.stRowTitle)
          .foregroundStyle(.stTextPrimary)
          if isAdmitted {
            Text(
              "EG-M is already downloaded on your Mac. Switch from Apple Intelligence for much more reliable summaries on 30+ minute meetings.",
              comment:
                "EnviousMeet EG-M upgrade card: body when EG-M is already downloaded locally."
            )
            .font(.stBody)
            .foregroundStyle(.stTextPrimary)
            .fixedSize(horizontal: false, vertical: true)
          } else {
            Text(
              "Switch from Apple Intelligence to EG-M for much more reliable summaries on 30+ minute meetings. Runs offline on your Mac (one-time \(EGMSummaryEngine.downloadSizeLabel) download).",
              comment:
                "EnviousMeet EG-M upgrade card: body disclosing the one-time download size."
            )
            .font(.stBody)
            .foregroundStyle(.stTextPrimary)
            .fixedSize(horizontal: false, vertical: true)
          }
          if downloadRefused {
            Text(
              "EG-M download couldn't start right now. Open Summaries settings to retry or manage the model.",
              comment: "EnviousMeet EG-M upgrade card: shown when manual download is refused."
            )
            .font(.stHelper)
            .foregroundStyle(.stError)
            .fixedSize(horizontal: false, vertical: true)
          }
          HStack(spacing: DesignSpacing.md) {
            Button {
              let switched = Self.performUpgrade(
                settings: settings, modelDelivery: modelDelivery, isAdmitted: isAdmitted)
              downloadRefused = !switched
            } label: {
              if isAdmitted {
                EnviousButtonLabel(
                  LocalizedStringResource(
                    "Switch to EG-M",
                    comment:
                      "EnviousMeet EG-M upgrade card: button when EG-M is already downloaded."
                  ),
                  size: .medium)
              } else {
                EnviousButtonLabel(
                  LocalizedStringResource(
                    "Download and switch to EG-M",
                    comment: "EnviousMeet EG-M upgrade card: button when EG-M must download first."
                  ),
                  size: .medium)
              }
            }
            .settingsButton(.filled, size: .medium, isEnabled: true)
            .accessibilityIdentifier("meetings.egmUpgrade.accept")

            if downloadRefused {
              Button {
                MeetingSummarySettingsLink.highlightChoice(navigation)
              } label: {
                EnviousButtonLabel(
                  LocalizedStringResource(
                    "Open Summaries settings",
                    comment:
                      "EnviousMeet EG-M upgrade card: opens Summaries and highlights engine choice after a refused download."
                  ),
                  size: .medium)
              }
              .settingsButton(.quiet, size: .medium, isEnabled: true)
              .accessibilityIdentifier("meetings.egmUpgrade.openSettings")
            }
          }
          .padding(.top, DesignSpacing.xs)
        }
        Spacer(minLength: 0)
        Button {
          settings.dismissEGMUpgradeNudge()
        } label: {
          EnviousCloseGlyph()
        }
        .buttonStyle(.plain)
        .help(String(localized: "Dismiss"))
        .accessibilityLabel(Text(verbatim: String(localized: "Dismiss")))
        .accessibilityIdentifier("meetings.egmUpgrade.dismiss")
      }
      .padding(DesignSpacing.xl)
      .background(Color.stAccent.opacity(0.08), in: RoundedRectangle(cornerRadius: DesignRadius.lg))
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("meetings.egmUpgrade.card")
    }
  }
}
