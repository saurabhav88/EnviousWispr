import EnviousWisprServices
import SwiftUI

/// #4532 W1'': the Accessibility warning sentences, shared by the History banner, the menu bar menu
/// and the Permissions row so each surface says what Grant does now.
enum AccessibilityWarningCopy {
  static func banner(_ warning: PermissionsService.AccessibilityWarning) -> LocalizedStringResource {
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
    }
  }

  static let menuStuck = LocalizedStringResource(
    "Shortcut not responding: fix Accessibility",
    comment: "Menu bar menu: the dictation shortcut cannot listen although Accessibility reads allowed.")
}

/// Compact warning banner shown when Accessibility permission is missing or the dictation shortcut
/// is stuck (#4532).
///
/// Displayed above the history split view, drawn like `RecordingStorageBanner` (#4611). "Fix Now"
/// opens the Permissions settings tab when access is not allowed; while stuck it runs Grant, which
/// does what the sentence says (one repair restart, then the Accessibility pane). "Dismiss" hides
/// it (a stuck warning for that stuck episode only).
struct AccessibilityWarningBanner: View {
  let warning: PermissionsService.AccessibilityWarning
  @Environment(PermissionsService.self) private var permissions
  @Environment(NavigationCoordinator.self) private var navigationCoordinator

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.lg) {
      Image(systemName: "exclamationmark.shield.fill")
        .foregroundStyle(.stWarning)
        .accessibilityHidden(true)

      Text(AccessibilityWarningCopy.banner(warning))
        .font(.stBody)
        .foregroundStyle(.stTextPrimary)
        .fixedSize(horizontal: false, vertical: true)

      Spacer(minLength: 0)

      Button {
        if warning == .notAllowed {
          navigationCoordinator.request(.appSettings(.permissions))
        } else {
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
