import EnviousWisprServices
import SwiftUI

/// Microphone and Accessibility status. Privacy has its own App Settings tab.
struct PermissionsSettingsView: View {
  @Environment(PermissionsService.self) private var permissions

  var body: some View {
    let resolvedMicrophone = permissions.resolvedMicrophoneStatus
    let resolvedAccessibility = permissions.resolvedAccessibilityGranted

    SettingsContentView {
      VStack(alignment: .leading, spacing: 10) {
        SettingsSectionHeading(map: .id(.sectionPermissions))
        BrandedSection {
          BrandedRow {
            SettingsRow(
              map: .id(.permissionMicrophone),
              icon: "mic", help: "Allow microphone access so EnviousWispr can record your voice. If access was denied, Request Access opens System Settings."
            ) {
              if resolvedMicrophone == .authorized {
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
              // #4532 W1'': stuck reads allowed, but Grant stays offered so the repair is reachable.
              if resolvedAccessibility == true, permissions.accessibilityProblem == nil {
                grantedStatus(
                  LocalizedStringResource(
                    "Accessibility access granted", comment: "Permissions settings: status when granted."))
              } else {
                Button {
                  if resolvedAccessibility == nil {
                    permissions.openAccessibilitySettings()
                  } else {
                    _ = permissions.requestAccessibilityAccess()
                  }
                } label: {
                  if let problem = permissions.accessibilityProblem, problem != .notAllowed {
                    EnviousButtonLabel("Fix Now")
                  } else {
                    EnviousButtonLabel(SettingsItemCopy.AppSettings.openSystemSettings)
                  }
                }
                .settingsButton(isEnabled: true)
                // While stuck this button reads "Fix Now" but keeps this map identity: search
                // lists the entry in every permission state today, because `.permissionState`
                // visibility is never evaluated (#5230 owns showing it only with its button).
                .settingsMapRegistration(.permissionAccessibilityOpenSettings)
              }
            }
            .rowStatus {
              if let problem = permissions.accessibilityProblem, problem != .notAllowed {
                Text(AccessibilityWarningCopy.banner(problem)).settingsHelperCopy()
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
