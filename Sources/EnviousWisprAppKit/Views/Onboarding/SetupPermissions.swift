@preconcurrency import AVFoundation
import EnviousWisprServices
import Foundation
import SwiftUI

/// Setup's Permissions screen logic (#4528 D4b, plan M81; mockup `isPermissions`, copy
/// verbatim). Pure presentation over the two live permission states; it reads and sends no flow
/// event. Auto-advance belongs to the flow (`readinessChanged` moves Permissions to Key).
enum SetupPermissions {
  /// The microphone row's state, from the live or cached `AVAuthorizationStatus` (`nil` while
  /// the initial off-main read has not yet resolved).
  enum Microphone: Equatable {
    case checking, notAsked, allowed, turnedOff

    /// Restricted (device management) and any future status read as turned off: the row then
    /// offers System Settings, never a request macOS would answer with no prompt.
    init(_ status: AVAuthorizationStatus?) {
      guard let status else {
        self = .checking
        return
      }
      switch status {
      case .notDetermined: self = .notAsked
      case .authorized: self = .allowed
      case .denied, .restricted: self = .turnedOff
      @unknown default: self = .turnedOff
      }
    }
  }

  /// What each row shows (mockup `micGranted`/`micAsk`/`micFix`, `axGranted`/`axAsk`/`axLater`).
  enum MicrophoneRow: Equatable { case checking, allowed, ask, fix }
  /// `limited` (#4923): allowed with Choose Apps; the row says it needs one quick fix and the
  /// repair box replaces the ordinary request control.
  enum AccessibilityRow: Equatable { case allowed, ask, later, limited }

  /// The two permissions the screen asks for; a row waits for System Settings after Open Settings.
  enum Permission: Hashable { case microphone, accessibility }

  static func microphoneRow(_ microphone: Microphone) -> MicrophoneRow {
    switch microphone {
    case .checking: .checking
    case .allowed: .allowed
    case .notAsked: .ask
    case .turnedOff: .fix
    }
  }

  /// Accessibility is asked only once the microphone is allowed ("Step 2 of 2" until then) and
  /// stays non-actionable while Accessibility status has not yet resolved.
  static func accessibilityRow(
    microphone: Microphone, accessibilityAllowed: Bool, accessibilityResolved: Bool = true,
    accessibilityLimited: Bool = false
  ) -> AccessibilityRow {
    guard accessibilityResolved else { return .later }
    if accessibilityLimited { return .limited }
    if accessibilityAllowed { return .allowed }
    return microphone == .allowed ? .ask : .later
  }

  /// #4923: where the Accessibility state comes from: the permission owner's classification, or
  /// raw trust where no classification is wired.
  enum AccessibilityInput: Equatable {
    case classified(PermissionsService.AccessibilityAccess?)
    case raw(Bool?)
  }

  /// #4923: the screen's Accessibility inputs. With the classification only full is allowed, and
  /// pending reads as not resolved yet (Checking, no progress); raw trust behaves as before.
  static func accessibilityInputs(_ input: AccessibilityInput) -> (
    allowed: Bool, resolved: Bool, limited: Bool
  ) {
    switch input {
    case .classified(nil), .classified(.pending?): (false, false, false)
    case .classified(.denied?): (false, true, false)
    case .classified(.limited?): (false, true, true)
    case .classified(.full?): (true, true, false)
    case .raw(let allowed): (allowed ?? false, allowed != nil, false)
    }
  }

  static func bothAllowed(
    _ microphone: Microphone, _ accessibilityAllowed: Bool, accessibilityResolved: Bool = true
  ) -> Bool {
    microphone == .allowed && accessibilityResolved && accessibilityAllowed
  }

  /// #5501: one switch between the legacy toggle and the Add / Override flow.
  static func usesAddMenu(
    version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
  ) -> Bool {
    version.majorVersion > 27 || (version.majorVersion == 27 && version.minorVersion >= 3)
  }

  /// System Settings pane breadcrumb for Accessibility by macOS version (#4922).
  /// macOS 27.0-27.2 renamed Accessibility to Device Control and Data Access.
  /// Starting with macOS 27.3, show the parent Privacy & Security category.
  static func accessibilitySettingsPane(
    version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
  ) -> LocalizedStringKey {
    if version.majorVersion < 27 {
      return "Privacy & Security › Accessibility"
    }
    if !usesAddMenu(version: version) {
      return "Privacy & Security › Device Control and Data Access"
    }
    return "Privacy & Security"
  }

  /// The pane a Settings Accessibility row names (#5544). From macOS 27.3 Setup shows its Add
  /// guide instead of a breadcrumb, so the row names the pane itself; earlier versions reuse
  /// Setup's breadcrumb. The version thresholds stay in the two functions above.
  static func settingsRowAccessibilityPane(
    version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
  ) -> LocalizedStringKey {
    usesAddMenu(version: version)
      ? "Privacy & Security › System & App Protection Override"
      : accessibilitySettingsPane(version: version)
  }

  static func title(
    _ microphone: Microphone, accessibilityAllowed: Bool, accessibilityResolved: Bool = true
  ) -> LocalizedStringKey {
    if bothAllowed(microphone, accessibilityAllowed, accessibilityResolved: accessibilityResolved) {
      return "Permissions are set"
    }
    return microphone == .turnedOff ? "One switch to flip" : "Two quick permissions"
  }

  static func subtitle(
    _ microphone: Microphone, accessibilityAllowed: Bool, accessibilityResolved: Bool = true
  ) -> LocalizedStringKey {
    bothAllowed(microphone, accessibilityAllowed, accessibilityResolved: accessibilityResolved)
      ? "Next, choose your dictation key."
      : "macOS asks before any app can listen or type.\nYou stay in control of both."
  }

  static func note(
    _ microphone: Microphone, accessibilityAllowed: Bool, waiting: Bool,
    accessibilityResolved: Bool = true, accessibilityLimited: Bool = false
  ) -> LocalizedStringKey {
    if accessibilityLimited && accessibilityResolved { return "Setup goes on by itself once it's fixed." }
    if waiting {
      if microphone == .allowed && usesAddMenu() {
        return "Waiting for approval in System Settings…"
      }
      return "Waiting for the switch in System Settings…"
    }
    if microphone == .checking || !accessibilityResolved { return "Checking permissions…" }
    return bothAllowed(
      microphone, accessibilityAllowed, accessibilityResolved: accessibilityResolved)
      ? "Taking you to your dictation key…" : "Setup continues once both permissions are on."
  }

  /// The in-card button: "Continue" for a never-asked microphone (#4590: Apple's HIG keeps "Allow"
  /// for the system alert that follows), else "Open Settings"; "Open again" after Open Settings
  /// until that permission is on, because a press then reopens System Settings.
  static func buttonTitle(row: Permission, microphone: Microphone, waiting: Bool)
    -> LocalizedStringKey
  {
    if waiting { return "Open again" }
    return row == .microphone && microphone == .notAsked ? "Continue" : "Open Settings"
  }

  static func buttonAccessibilityName(row: Permission, microphone: Microphone, waiting: Bool)
    -> LocalizedStringKey
  {
    if waiting { return "Open System Settings again" }
    return row == .microphone && microphone == .notAsked
      ? "Continue to microphone access" : "Open System Settings"
  }

  /// Whether a press leaves the row waiting for System Settings. A never-asked microphone shows
  /// the macOS prompt instead, whose answer arrives as a new state.
  static func pressWaits(row: Permission, microphone: Microphone) -> Bool {
    !(row == .microphone && microphone == .notAsked)
  }

  /// The rows waiting for the switch in System Settings (view-local state, held by the screen).
  struct Waiting: Equatable {
    private(set) var rows: Set<Permission> = []

    init(_ rows: Set<Permission> = []) { self.rows = rows }

    var isEmpty: Bool { rows.isEmpty }
    func contains(_ row: Permission) -> Bool { rows.contains(row) }

    /// Records a press and returns whether it is a repeat (the row was already waiting), which
    /// reopens System Settings instead of asking macOS again.
    mutating func press(_ row: Permission, microphone: Microphone) -> Bool {
      let again = rows.contains(row)
      if SetupPermissions.pressWaits(row: row, microphone: microphone) { rows.insert(row) }
      return again
    }

    /// Stops waiting on every permission that is now on.
    mutating func sync(microphone: Microphone, accessibilityAllowed: Bool) {
      if microphone == .allowed { rows.remove(.microphone) }
      if accessibilityAllowed { rows.remove(.accessibility) }
    }
  }
}

/// The screen's actions, injected so the view never touches `PermissionsService` itself.
@MainActor
struct SetupPermissionsActions {
  /// Microphone: the macOS prompt when never asked, else the Microphone pane (again on a repeat).
  var microphone: @MainActor () async -> Void
  /// Accessibility: `again` is false on the first press (the macOS alert that lists the app) and
  /// true afterwards (the Accessibility pane), so a person who dismissed the alert is not stuck.
  var accessibility: @MainActor (_ again: Bool) -> Void
  /// #4923: the repair box's Open Settings, straight to System Settings (never a request).
  var openAccessibilitySettings: @MainActor () -> Void = {}

  /// The live owners. While the DEBUG simulation is on, every path shows no prompt and opens no
  /// pane (`PermissionsService.simulated`).
  static func live(_ permissions: PermissionsService) -> SetupPermissionsActions {
    SetupPermissionsActions(
      microphone: { await permissions.requestMicrophoneAccessOrOpenSettings() },
      accessibility: { again in
        if again {
          permissions.openAccessibilitySettings()
        } else {
          _ = permissions.requestAccessibilityAccess(openSettingsOnDenial: SetupPermissions.usesAddMenu())
        }
      },
      openAccessibilitySettings: { permissions.openAccessibilitySettings() })
  }
}
