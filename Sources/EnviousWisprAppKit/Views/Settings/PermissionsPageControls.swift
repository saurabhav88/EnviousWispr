import AVFoundation
import EnviousWisprServices

/// #5230: which control each Permissions row draws. `PermissionsSettingsView` and Settings search
/// both read this, so search lists a permission action only while its button is on the page.
enum PermissionsPageControls {
  enum Accessibility: Equatable {
    /// The green "Allowed" badge; no button.
    case granted
    /// The "Open System Settings" button.
    case openSystemSettings
    /// The same button reading "Fix Now" while the shortcut is stuck (#4532 W1'').
    case fixNow
  }

  /// Stuck reads allowed, but the button stays so the repair is reachable (#4532 W1'').
  static func accessibility(
    resolved: Bool?, problem: PermissionsService.AccessibilityWarning?
  ) -> Accessibility {
    if resolved == true, problem == nil { return .granted }
    if let problem, problem != .notAllowed { return .fixNow }
    return .openSystemSettings
  }

  /// "Request Access" shows until access is granted, including before the first read.
  static func microphoneRequestShown(_ status: AVAuthorizationStatus?) -> Bool {
    status != .authorized
  }

  /// The search entries whose button is not on the page.
  static func hiddenSearchEntries(
    accessibility: Accessibility, microphoneRequestShown: Bool
  ) -> Set<SettingsMapID> {
    var hidden: Set<SettingsMapID> = []
    if accessibility != .openSystemSettings { hidden.insert(.permissionAccessibilityOpenSettings) }
    if !microphoneRequestShown { hidden.insert(.permissionMicrophoneRequest) }
    return hidden
  }

  @MainActor
  static func hiddenSearchEntries(_ permissions: PermissionsService) -> Set<SettingsMapID> {
    hiddenSearchEntries(
      accessibility: accessibility(
        resolved: permissions.resolvedAccessibilityGranted,
        problem: permissions.accessibilityProblem),
      microphoneRequestShown: microphoneRequestShown(permissions.resolvedMicrophoneStatus))
  }
}
