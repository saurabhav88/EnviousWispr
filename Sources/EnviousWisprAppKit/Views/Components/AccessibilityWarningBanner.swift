import EnviousWisprServices
import SwiftUI

/// #4532 W1'': the Accessibility warning sentences, shared by the History banner, the menu bar menu
/// and the Permissions row so each surface says what Grant does now. `keyIsBareModifier` is the
/// record binding's `isBareModifier`: only the limited sentence depends on it (#4923, Q-A).
enum AccessibilityWarningCopy {
  static func banner(
    _ warning: PermissionsService.AccessibilityWarning, keyIsBareModifier: Bool
  ) -> LocalizedStringResource {
    switch warning {
    case .notAllowed:
      LocalizedStringResource(
        "Paste needs Accessibility permission.",
        comment:
          "History: banner shown while the app cannot paste because Accessibility permission is off.")
    case .stuckWillRestart:
      LocalizedStringResource(
        "Your dictation shortcut stopped responding. Fix Now restarts EnviousWispr to repair it.",
        comment:
          "History banner and Permissions settings: Accessibility reads allowed but the dictation shortcut cannot listen; Fix Now restarts the app once.")
    case .stuckOpensSettings:
      // One wording for every macOS version. On 27.3 Fix Now opens System & App Protection
      // Override, which this sentence does not name; version-aware wording is not added because
      // this state needs a repair restart that did not fix the shortcut (founder 2026-12-04: skip
      // rare cases; #4532 PR Known limits).
      LocalizedStringResource(
        "Your dictation shortcut still isn't responding. Open Accessibility settings, turn EnviousWispr off, then turn it on again.",
        comment:
          "History banner and Permissions settings: the shortcut is still stuck after the repair restart, although the EnviousWispr switch may already show on; Fix Now opens the Accessibility pane.")
    case .limited:
      limited(keyIsBareModifier: keyIsBareModifier)
    }
  }

  /// #4923: Choose Apps blocks a one-key shortcut entirely; a key combination still starts
  /// dictation, but paste into some apps fails (founder Q-A, 2026-12-05).
  static func limited(keyIsBareModifier: Bool) -> LocalizedStringResource {
    keyIsBareModifier
      ? LocalizedStringResource(
        "Your dictation key is blocked.",
        comment:
          "History banner and menu bar menu: on macOS 27.3 Accessibility was allowed with Choose Apps instead of Override System Protections, so the one-key dictation shortcut cannot be heard; Fix Now opens the Permissions settings page.")
      : LocalizedStringResource(
        "Paste is blocked in some apps.",
        comment:
          "History banner and menu bar menu: on macOS 27.3 Accessibility was allowed with Choose Apps instead of Override System Protections; the key-combination shortcut still works but pasting into some apps fails. Fix Now opens the Permissions settings page.")
  }

  static let menuStuck = LocalizedStringResource(
    "Shortcut not responding: fix Accessibility",
    comment: "Menu bar menu: the dictation shortcut cannot listen although Accessibility reads allowed.")
}

/// Compact warning banner shown when Accessibility permission is missing or the dictation shortcut
/// is stuck (#4532).
///
/// Displayed above the history split view, drawn like `RecordingStorageBanner` (#4611). "Fix Now"
/// opens the Permissions settings tab when access is not allowed or limited (#4923); while stuck it
/// runs Grant, which does what the sentence says (one repair restart, then the Accessibility
/// pane). "Dismiss" hides it (a stuck or limited warning for that episode only).
struct AccessibilityWarningBanner: View {
  let warning: PermissionsService.AccessibilityWarning
  @Environment(PermissionsService.self) private var permissions
  @Environment(NavigationCoordinator.self) private var navigationCoordinator
  @Environment(SettingsManager.self) private var settings

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.lg) {
      Image(systemName: "exclamationmark.shield.fill")
        .foregroundStyle(.stWarning)
        .accessibilityHidden(true)

      Text(
        AccessibilityWarningCopy.banner(
          warning, keyIsBareModifier: settings.shortcutBindings.record.isBareModifier))
        .font(.stBody)
        .foregroundStyle(.stTextPrimary)
        .fixedSize(horizontal: false, vertical: true)

      Spacer(minLength: 0)

      Button {
        switch warning {
        case .notAllowed, .limited:
          navigationCoordinator.request(.appSettings(.permissions))
        case .stuckWillRestart, .stuckOpensSettings:
          _ = permissions.requestAccessibilityAccess()
        }
      } label: {
        EnviousButtonLabel("Fix Now", size: .medium)
      }
      .settingsButton(.outlined, size: .medium, isEnabled: true)

      Button {
        permissions.dismissAccessibilityWarning()
      } label: {
        EnviousCloseGlyph()
      }
      .buttonStyle(.plain)
      .help(Text("Dismiss", comment: "Accessibility warning banner: hides the banner."))
      .accessibilityLabel(Text("Dismiss", comment: "Accessibility warning banner: hides the banner."))
    }
    .padding(DesignSpacing.xl)
    .background(
      Color.stWarning.opacity(0.12), in: RoundedRectangle(cornerRadius: DesignRadius.lg)
    )
    .accessibilityElement(children: .contain)
    .padding(.horizontal, DesignSpacing.xl)
    .padding(.top, DesignSpacing.md)
  }
}
