import EnviousWisprServices
import SwiftUI

/// #5470: the parts App Settings → Permissions and EnviousMeet → Permissions share, so the two
/// pages draw a permission the same way.

/// The green "Allowed" badge (founder, 2026-10-03). VoiceOver keeps the full sentence, `spoken`,
/// so the spoken status still names the permission.
struct PermissionAllowedBadge: View {
  let spoken: LocalizedStringResource

  var body: some View {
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
    .accessibilityLabel(Text(spoken))
  }
}

/// The "Request Access" button of a permission row. `spoken` names the permission, so the
/// VoiceOver Buttons list tells apart a page's several Request Access buttons.
struct PermissionRequestButton: View {
  let spoken: LocalizedStringResource
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      EnviousButtonLabel(SettingsItemCopy.AppSettings.requestAccess)
    }
    .accessibilityLabel(Text(spoken))
    .settingsButton(isEnabled: true)
  }
}

/// Where a permission row is drawn. App Settings registers its buttons with Settings search;
/// EnviousMeet's rows are status lines that search never lands on (R34).
enum PermissionRowHost {
  case appSettings
  case enviousMeet
}

/// The right side of a Microphone row: the badge or Request Access. Before the first read
/// Request Access opens System Settings; once refused, macOS never asks again, so it opens
/// System Settings then too (#2549).
struct MicrophoneRowControl: View {
  let host: PermissionRowHost
  @Environment(PermissionsService.self) private var permissions

  var body: some View {
    let resolved = permissions.resolvedMicrophoneStatus
    switch PermissionsPageControls.microphone(resolved) {
    case .granted:
      PermissionAllowedBadge(
        spoken: LocalizedStringResource(
          "Microphone access granted", comment: "Permissions settings: status when granted."))
    case .request, .denied:
      let button = PermissionRequestButton(
        spoken: LocalizedStringResource(
          "Request microphone access",
          comment: "Permissions: what VoiceOver says for the microphone's Request Access button.")
      ) {
        if resolved == nil {
          permissions.openMicrophoneSettingsPane()
        } else {
          Task { await permissions.requestMicrophoneAccessOrOpenSettings() }
        }
      }
      switch host {
      case .appSettings: button.settingsMapRegistration(.permissionMicrophoneRequest)
      case .enviousMeet: button.settingsArrivalWithoutInheritedPlace()
      }
    case .unavailable:
      EmptyView()
    }
  }
}

/// The line under a Microphone row's purpose when access is denied or blocked.
struct MicrophoneRowStatus: View {
  @Environment(PermissionsService.self) private var permissions

  var body: some View {
    switch PermissionsPageControls.microphone(permissions.resolvedMicrophoneStatus) {
    case .denied: Text("Microphone access denied").settingsHelperCopy()
    case .unavailable: PermissionUnavailableLine()
    case .granted, .request: EmptyView()
    }
  }
}

/// The right side of an Accessibility row: the badge, "Checking permissions…", or the one button.
/// The Choose Apps repair box, pending restart included, draws nothing here;
/// `AccessibilityRowStatus` holds it.
struct AccessibilityRowControl: View {
  let control: PermissionsPageControls.Accessibility
  let host: PermissionRowHost

  var body: some View {
    switch control {
    case .granted:
      PermissionAllowedBadge(
        spoken: LocalizedStringResource(
          "Accessibility access granted", comment: "Permissions settings: status when granted."))
    case .checking:
      // #4923: the posting answer has not arrived; never the Allowed badge.
      Text("Checking permissions…").settingsHelperCopy()
    case .chooseAppsRepair, .restartPending:
      EmptyView()
    case .openSystemSettings, .fixNow:
      AccessibilityRowButton(control: control, host: host)
    }
  }
}

/// The lines under an Accessibility row's title: the Choose Apps repair box, the stuck banner, or
/// the not-allowed lines.
struct AccessibilityRowStatus: View {
  let control: PermissionsPageControls.Accessibility
  let host: PermissionRowHost
  @Environment(PermissionsService.self) private var permissions
  @Environment(SettingsManager.self) private var settings

  var body: some View {
    if control == .chooseAppsRepair || control == .restartPending {
      // #4923: the shared box without Setup's footer. Its one button opens the same pane as
      // "Open System Settings" and carries that search arrival. #5647: no button while pending.
      ChooseAppsRepairBox(
        host: .settings, restartRefused: permissions.limitedRelaunchRefused,
        restartPending: control == .restartPending
      ) {
        AccessibilityRowButton(control: .chooseAppsRepair, host: host)
      }
    } else if control == .fixNow, let problem = permissions.accessibilityProblem {
      Text(
        AccessibilityWarningCopy.banner(
          problem, keyIsBareModifier: settings.shortcutBindings.record.isBareModifier)
      ).settingsHelperCopy()
    } else if permissions.resolvedAccessibilityGranted == false {
      Text("Accessibility needed for modifier keys used on their own and for pasting")
        .settingsHelperCopy()
      // The next step for a Mac owner: the System Settings pane where EnviousWispr is turned on,
      // named for this macOS version (#5544).
      Text(SetupPermissions.settingsRowAccessibilityPane())
      .font(.stRowHelper)
      .foregroundStyle(.stTextSecondary)
      .fixedSize(horizontal: false, vertical: true)
      #if DEBUG
        // Development builds only: a rebuilt app has a new signature, so macOS asks again.
        Text(verbatim: "After rebuilding the app you may need to re-grant this permission.")
          .font(.stRowHelper)
          .foregroundStyle(.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      #endif
    }
  }
}

/// The row's one Accessibility button, wherever it is drawn, so search arrives at whichever is on
/// the page. While stuck it reads "Fix Now" and search hides the entry (#5230); in the Choose Apps
/// box it reads "Open Settings" and opens the same pane with no prompt (#4923).
struct AccessibilityRowButton: View {
  let control: PermissionsPageControls.Accessibility
  let host: PermissionRowHost
  @Environment(PermissionsService.self) private var permissions

  var body: some View {
    let button = Button {
      if control == .chooseAppsRepair || permissions.resolvedAccessibilityGranted == nil {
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

    switch host {
    case .appSettings:
      button.settingsMapRegistration(.permissionAccessibilityOpenSettings)
    case .enviousMeet:
      button.settingsArrivalWithoutInheritedPlace()
    }
  }
}

/// A permission a device profile blocks: no button can help, so the row says so plainly.
struct PermissionUnavailableLine: View {
  var body: some View {
    Text(
      "Not available on this Mac.",
      comment: "Permissions: the line under a permission a device profile blocks."
    ).settingsHelperCopy()
  }
}
