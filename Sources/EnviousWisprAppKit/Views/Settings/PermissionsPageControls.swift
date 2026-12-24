import AVFoundation
import EnviousWisprAudio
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
    /// #5647: the app is about to restart itself to finish the repair: the box says so, with no
    /// steps and no button.
    case restartPending
    /// #4923: the posting answer for this grant has not arrived: "Checking permissions…", never
    /// the badge, and no button.
    case checking
  }

  /// Stuck reads allowed, but the button stays so the repair is reachable (#4532 W1''). `access`
  /// is the committed classification (`resolvedAccessibilityAccess`); with the posting check off
  /// it never reads pending or limited, so the row behaves as before. #5625: a repair under
  /// way keeps the box while access reads off or pending. #5647: a pending restart wins over all.
  static func accessibility(
    resolved: Bool?, access: PermissionsService.AccessibilityAccess?,
    problem: PermissionsService.AccessibilityWarning?, repairUnderway: Bool = false,
    restartPending: Bool = false
  ) -> Accessibility {
    if restartPending { return .restartPending }
    if repairUnderway || problem == .limited || access == .limited { return .chooseAppsRepair }
    // Pending wins over stuck: an AX-only re-grant can restore trust while the listener still
    // reads stuck, before this grant's posting answer says whether it is Choose Apps.
    if access == .pending { return .checking }
    if let problem, problem != .notAllowed { return .fixNow }
    if resolved == true, problem == nil { return .granted }
    return .openSystemSettings
  }

  /// #5470: what a microphone or calendar row draws, on App Settings and on EnviousMeet.
  enum Access: Equatable {
    /// The green "Allowed" badge; no button.
    case granted
    /// "Request Access" with no status line: never asked, or not read yet.
    case request
    /// "<X> access denied" and "Request Access", which opens System Settings.
    case denied
    /// Blocked by a device profile: the plain line "Not available on this Mac." and no button.
    case unavailable
  }

  /// `nil` is the first read still on its way: the button shows, so the row is never empty.
  static func microphone(_ status: AVAuthorizationStatus?) -> Access {
    switch status {
    case .authorized: return .granted
    case .denied: return .denied
    case .restricted: return .unavailable
    default: return .request
    }
  }

  static func calendar(_ status: CalendarAccess.Status) -> Access {
    switch status {
    case .granted: return .granted
    case .denied: return .denied
    case .notAsked: return .request
    case .unavailable: return .unavailable
    }
  }

  /// #5470: what the EnviousMeet call sound row draws.
  enum CallSound: Equatable {
    case granted
    /// "Request Access", which makes macOS ask.
    case request
    /// "Call sound access denied" and "Request Access", which opens System Settings.
    case denied
    /// The permission cannot be read or asked on this macOS: "macOS asks the first time you
    /// record the call sound." and "Request Access", which opens System Settings.
    case cannotAsk
    /// "Record only my voice" is on: a plain line, no button.
    case notUsed
    /// Below macOS 14.2: a plain line, no button.
    case olderMac
  }

  /// `status` nil is the first read still on its way. An unknown answer never reads allowed.
  static func callSound(
    supported: Bool, captureOn: Bool, canAsk: Bool, status: SystemAudioPermission.Status?
  ) -> CallSound {
    guard supported else { return .olderMac }
    guard captureOn else { return .notUsed }
    switch status {
    case .granted: return .granted
    case .denied: return .denied
    case .unknown, nil: return canAsk ? .request : .cannotAsk
    }
  }

  /// "Request Access" shows until access is granted, including before the first read, except
  /// when a device profile blocks the microphone and no button can help (#5470).
  static func microphoneRequestShown(_ status: AVAuthorizationStatus?) -> Bool {
    [.request, .denied].contains(microphone(status))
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

  /// The Accessibility row's control for the live permission state, on every page that draws
  /// the row.
  @MainActor
  static func accessibility(_ permissions: PermissionsService) -> Accessibility {
    accessibility(
      resolved: permissions.resolvedAccessibilityGranted,
      access: permissions.resolvedAccessibilityAccess,
      problem: permissions.accessibilityProblem,
      repairUnderway: permissions.accessibilityRepairUnderway,
      restartPending: permissions.limitedRestartPending)
  }

  @MainActor
  static func hiddenSearchEntries(_ permissions: PermissionsService) -> Set<SettingsMapID> {
    hiddenSearchEntries(
      accessibility: accessibility(permissions),
      microphoneRequestShown: microphoneRequestShown(permissions.resolvedMicrophoneStatus))
  }
}
