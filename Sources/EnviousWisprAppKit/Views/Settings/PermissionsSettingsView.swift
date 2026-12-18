import EnviousWisprServices
import SwiftUI

/// Microphone and Accessibility status. Privacy has its own App Settings tab. EnviousMeet's
/// Permissions tab draws these rows with the same parts (#5470, `PermissionRowParts.swift`).
struct PermissionsSettingsView: View {
  @Environment(PermissionsService.self) private var permissions

  var body: some View {
    let accessibilityControl = PermissionsPageControls.accessibility(
      resolved: permissions.resolvedAccessibilityGranted,
      access: permissions.resolvedAccessibilityAccess,
      problem: permissions.accessibilityProblem)

    SettingsContentView {
      VStack(alignment: .leading, spacing: 10) {
        SettingsSectionHeading(map: .id(.sectionPermissions))
        BrandedSection {
          BrandedRow {
            SettingsRow(
              map: .id(.permissionMicrophone),
              icon: "mic",
              help:
                "Allow microphone access so EnviousWispr can record your voice. If access was denied, Request Access opens System Settings."
            ) {
              MicrophoneRowControl(host: .appSettings)
            }
            .rowStatus {
              MicrophoneRowStatus()
            }
          }
          BrandedRow(showDivider: false) {
            SettingsRow(
              map: .id(.permissionAccessibility),
              icon: "hand.raised",
              help:
                "Allow Accessibility access so a modifier key used on its own works as a keybind and EnviousWispr can paste your dictation into other apps."
            ) {
              AccessibilityRowControl(control: accessibilityControl, host: .appSettings)
            }
            .rowStatus {
              AccessibilityRowStatus(control: accessibilityControl, host: .appSettings)
            }
          }
        }
      }
    }
  }
}
