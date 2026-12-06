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
    /// #4923: Choose Apps. The repair box replaces the badge and button; its one "Open Settings"
    /// button opens the same Accessibility pane and keeps this row's search identity.
    case chooseAppsRepair
    /// #4923: the posting answer for this grant has not arrived: "Checking permissions…", never
    /// the badge, and no button.
    case checking
  }

  /// Stuck reads allowed, but the button stays so the repair is reachable (#4532 W1''). `access`
  /// is the committed classification (`resolvedAccessibilityAccess`); with the posting check off
  /// it never reads pending or limited, so the row behaves as before.
  static func accessibility(
    resolved: Bool?, access: PermissionsService.AccessibilityAccess?,
    problem: PermissionsService.AccessibilityWarning?
  ) -> Accessibility {
    if problem == .limited || access == .limited { return .chooseAppsRepair }
    // Pending wins over stuck: an AX-only re-grant can restore trust while the listener still
    // reads stuck, before this grant's posting answer says whether it is Choose Apps.
    if access == .pending { return .checking }
    if let problem, problem != .notAllowed { return .fixNow }
    if resolved == true, problem == nil { return .granted }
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
    // The repair box's "Open Settings" opens the same pane, so the entry stays listed (#4923).
    if ![.openSystemSettings, .chooseAppsRepair].contains(accessibility) {
      hidden.insert(.permissionAccessibilityOpenSettings)
    }
    if !microphoneRequestShown { hidden.insert(.permissionMicrophoneRequest) }
    return hidden
  }

  @MainActor
  static func hiddenSearchEntries(_ permissions: PermissionsService) -> Set<SettingsMapID> {
    hiddenSearchEntries(
      accessibility: accessibility(
        resolved: permissions.resolvedAccessibilityGranted,
        access: permissions.resolvedAccessibilityAccess, problem: permissions.accessibilityProblem),
      microphoneRequestShown: microphoneRequestShown(permissions.resolvedMicrophoneStatus))
  }
}
