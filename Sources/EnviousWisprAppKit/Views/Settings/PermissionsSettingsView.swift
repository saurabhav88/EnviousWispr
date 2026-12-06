import EnviousWisprServices
import SwiftUI

/// Microphone and Accessibility status. Privacy has its own App Settings tab.
struct PermissionsSettingsView: View {
  @Environment(PermissionsService.self) private var permissions
  @Environment(SettingsManager.self) private var settings

  var body: some View {
    let resolvedMicrophone = permissions.resolvedMicrophoneStatus
    let resolvedAccessibility = permissions.resolvedAccessibilityGranted
    let accessibilityControl = PermissionsPageControls.accessibility(
      resolved: resolvedAccessibility, access: permissions.resolvedAccessibilityAccess,
      problem: permissions.accessibilityProblem)

    SettingsContentView {
      VStack(alignment: .leading, spacing: 10) {
        SettingsSectionHeading(map: .id(.sectionPermissions))
        BrandedSection {
          BrandedRow {
            SettingsRow(
              map: .id(.permissionMicrophone),
              icon: "mic", help: "Allow microphone access so EnviousWispr can record your voice. If access was denied, Request Access opens System Settings."
            ) {
              if !PermissionsPageControls.microphoneRequestShown(resolvedMicrophone) {
                grantedStatus(
                  LocalizedStringResource(
                    "Microphone access granted", comment: "Permissions settings: status when granted."))
              } else {
                Button {
                  if resolvedMicrophone == nil {
                    permissions.openMicrophoneSettingsPane()
                  } else {
                    requestMicrophone()
                  }
                } label: {
                  EnviousButtonLabel(SettingsItemCopy.AppSettings.requestAccess)
                }
                .settingsButton(isEnabled: true)
                .settingsMapRegistration(.permissionMicrophoneRequest)
              }
            }
            .rowStatus {
              if let resolvedMicrophone, resolvedMicrophone != .authorized {
                Text("Microphone access denied").settingsHelperCopy()
              }
            }
          }
          BrandedRow(showDivider: false) {
            SettingsRow(
              map: .id(.permissionAccessibility),
              icon: "hand.raised",
              help: "Allow Accessibility access so a modifier key used on its own works as a keybind and EnviousWispr can paste your dictation into other apps."
            ) {
              switch accessibilityControl {
              case .granted:
                grantedStatus(
                  LocalizedStringResource(
                    "Accessibility access granted", comment: "Permissions settings: status when granted."))
              case .checking:
                // #4923: the posting answer has not arrived; never the Allowed badge.
                Text("Checking permissions…").settingsHelperCopy()
              case .chooseAppsRepair:
                // #4923: the repair box below replaces the badge and the button.
                EmptyView()
              case .openSystemSettings, .fixNow:
                accessibilityButton(accessibilityControl, resolved: resolvedAccessibility)
              }
            }
            .rowStatus {
              if accessibilityControl == .chooseAppsRepair {
                // #4923: the shared box without Setup's footer. Its one button opens the same
                // pane as "Open System Settings" and carries that search arrival.
                ChooseAppsRepairBox(host: .settings, restartRefused: permissions.limitedRelaunchRefused) {
                  accessibilityButton(.chooseAppsRepair, resolved: resolvedAccessibility)
                }
              } else if accessibilityControl == .fixNow, let problem = permissions.accessibilityProblem {
                Text(
                  AccessibilityWarningCopy.banner(
                    problem, keyIsBareModifier: settings.shortcutBindings.record.isBareModifier)
                ).settingsHelperCopy()
              } else if resolvedAccessibility == false {
                Text("Accessibility needed for modifier keys used on their own and for pasting").settingsHelperCopy()
                Text("After rebuilding the app you may need to re-grant this permission.")
                  .font(.stRowHelper)
                  .foregroundStyle(.stTextSecondary)
                  .fixedSize(horizontal: false, vertical: true)
              }
            }
          }
        }
      }
    }
  }

  /// The row's one Accessibility button, wherever it is drawn, so search arrives at whichever is
  /// on the page. While stuck it reads "Fix Now" and search hides the entry (#5230); in the Choose
  /// Apps box it reads "Open Settings" and opens the same pane with no prompt (#4923).
  private func accessibilityButton(
    _ control: PermissionsPageControls.Accessibility, resolved: Bool?
  ) -> some View {
    Button {
      if control == .chooseAppsRepair || resolved == nil {
        permissions.openAccessibilitySettings()
      } else {
        _ = permissions.requestAccessibilityAccess()
      }
    } label: {
      switch control {
      case .fixNow: EnviousButtonLabel("Fix Now")
      case .chooseAppsRepair: EnviousButtonLabel("Open Settings")
      default: EnviousButtonLabel(SettingsItemCopy.AppSettings.openSystemSettings)
      }
    }
    .settingsButton(isEnabled: true)
    // VoiceOver says "Open System Settings" for the box's shorter "Open Settings", as Setup does.
    .accessibilityLabel(
      control == .fixNow ? Text("Fix Now") : Text(SettingsItemCopy.AppSettings.openSystemSettings))
    .settingsMapRegistration(.permissionAccessibilityOpenSettings)
  }

  /// The green "Allowed" badge (founder, 2026-10-03). VoiceOver keeps the
  /// full sentence, `text`, so the spoken status still names the permission.
  private func grantedStatus(_ text: LocalizedStringResource) -> some View {
    HStack(spacing: 6) {
      Circle().fill(Color.stSuccess).frame(width: 6, height: 6)
      Text("Allowed", comment: "Permissions settings: the pill shown when a permission is granted.")
    }
    .font(.stHelper.weight(.semibold))
    .foregroundStyle(.stSuccess)
    .padding(.horizontal, 10)
    .padding(.vertical, 4)
    .background(Color.stSuccess.opacity(0.14), in: EnviousButtonFace.roundedRectangle)
    .fixedSize()
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Text(text))
  }

  private func requestMicrophone() {
    Task {
      // #2549: `requestMicrophoneAccess()` is a guaranteed no-op once
      // already denied — Apple never re-shows the system dialog after
      // an explicit deny. This shared method sends the user to System
      // Settings instead when that is the case.
      await permissions.requestMicrophoneAccessOrOpenSettings()
    }
  }
}
