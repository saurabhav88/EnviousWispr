import AppKit
import ApplicationServices
import EnviousWisprCore
import EnviousWisprServices

/// Sampled live focus for a manual paste (Paste Last or History Paste) into a pinned target app
/// (#1070, #4792). Carried to the final pre-post check on both sync remote and async Screen Sharing
/// routes so focus or window drift is always caught.
public struct ManualPasteFocusSnapshot: @unchecked Sendable {
  public let element: AXUIElement?
  public let window: AXUIElement?
  public let diagnostics: PasteElementDiagnostics
  public let roleIsTextField: Bool
  public let windowIdentifier: PasteFocusWindowIdentifier

  public init(
    element: AXUIElement?,
    window: AXUIElement?,
    diagnostics: PasteElementDiagnostics,
    roleIsTextField: Bool,
    windowIdentifier: PasteFocusWindowIdentifier
  ) {
    self.element = element
    self.window = window
    self.diagnostics = diagnostics
    self.roleIsTextField = roleIsTextField
    self.windowIdentifier = windowIdentifier
  }
}

/// Shared live-focus-aware manual delivery decision consumed by both `LastDictationAction` and
/// `HistoryPaste` (#1070, folded #4792).
public enum ManualPasteDeliveryPlan: Equatable, Sendable {
  /// Native app OR a confirmed native text field inside a remote client.
  case nativePaste(restoreClipboard: Bool, markTransient: Bool)
  /// Confirmed third-party remote canvas when user opted in (`controlV` or `commandV`).
  /// Always keeps the dictation on the clipboard (`restore = false, markTransient = false`).
  case remotePaste(modifier: PasteService.PasteKeyModifier)
  /// Apple Screen Sharing with `Use Shared Clipboard` confirmed ON.
  /// Always keeps the dictation on the clipboard, bounces focus to sync, re-verifies, then posts
  /// framed `Cmd+V`.
  case screenSharingPaste
  /// Remote client where pasting is off, focus is unconfirmed, or Screen Sharing Shared Clipboard
  /// is off/unreadable. Copies with `restore = false, markTransient = false` and posts NO keystroke.
  case copyOnly(reason: ClipboardFallbackReason)

  /// Pure delivery resolver shared by Paste Last and History Paste.
  public static func resolve(
    targetBundleID: String?,
    elementPresent: Bool,
    roleIsTextField: Bool,
    focusRole: String?,
    focusSubrole: String?,
    focusSubroleRead: PasteSubroleRead,
    capturedWindowIdentifier: PasteFocusWindowIdentifier,
    restoreClipboard: Bool,
    markTransient: Bool,
    remoteDesktopPasteMode: RemoteDesktopPasteMode,
    screenSharingSharedClipboard: PasteService.ScreenSharingClipboardState
  ) -> ManualPasteDeliveryPlan {
    guard SelectionAcquisition.isKeystrokeForwarding(targetBundleID) else {
      return .nativePaste(restoreClipboard: restoreClipboard, markTransient: markTransient)
    }

    let classification = classifyPasteFocus(
      elementPresent: elementPresent,
      roleIsTextField: roleIsTextField,
      targetBundleID: targetBundleID,
      focusRole: focusRole,
      focusSubrole: focusSubrole,
      focusSubroleRead: focusSubroleRead,
      remoteDesktopPasteMode: remoteDesktopPasteMode,
      screenSharingSharedClipboard: screenSharingSharedClipboard,
      capturedWindowIdentifier: capturedWindowIdentifier)

    switch classification {
    case .textField:
      return .nativePaste(restoreClipboard: restoreClipboard, markTransient: markTransient)
    case .remoteSession:
      if SelectionAcquisition.isScreenSharing(targetBundleID) {
        return .screenSharingPaste
      }
      let modifier: PasteService.PasteKeyModifier =
        remoteDesktopPasteMode == .controlV ? .control : .command
      return .remotePaste(modifier: modifier)
    case .nonText, .missing:
      let reason: ClipboardFallbackReason
      if SelectionAcquisition.isScreenSharing(targetBundleID), focusRole == "AXSharedScreen" {
        reason =
          screenSharingSharedClipboard == .off
          ? .screenSharingClipboardOff : .screenSharingClipboardUnreadable
      } else {
        reason = .remoteCopied
      }
      return .copyOnly(reason: reason)
    }
  }

  /// Sample live focus of `target` (when it is a known remote client) and resolve the delivery
  /// plan plus the focus snapshot to carry to the final pre-post check.
  @MainActor
  public static func resolveLive(
    for target: NSRunningApplication,
    focusedElement overrideElement: AXUIElement? = nil,
    restoreClipboard: Bool,
    markTransient: Bool,
    remoteDesktopPasteMode: RemoteDesktopPasteMode
  ) -> (plan: ManualPasteDeliveryPlan, snapshot: ManualPasteFocusSnapshot?) {
    let bundleID = target.bundleIdentifier
    guard SelectionAcquisition.isKeystrokeForwarding(bundleID) else {
      return (.nativePaste(restoreClipboard: restoreClipboard, markTransient: markTransient), nil)
    }

    // #1070: sample focused element, window, role, subrole, and text-field status under ONE
    // monotonic cumulative deadline so an unresponsive remote client fails closed to copy-only
    // without stalling the main thread.
    guard
      let sampled = PasteService.sampleManualFocus(
        pid: target.processIdentifier, overrideElement: overrideElement)
    else {
      let reason: ClipboardFallbackReason =
        SelectionAcquisition.isScreenSharing(bundleID)
        ? .screenSharingClipboardUnreadable : .remoteCopied
      return (.copyOnly(reason: reason), nil)
    }
    let element = sampled.element
    let window = sampled.window
    let diagnostics = sampled.diagnostics
    let isTextField = sampled.roleIsTextField
    let windowID: PasteFocusWindowIdentifier =
      if bundleID == SelectionAcquisition.utmBundleIdentifier {
        window != nil
          ? PasteService.windowIdentifier(ofWindow: window)
          : PasteService.windowIdentifier(of: element)
      } else {
        .unreadable
      }
    let screenSharingState: PasteService.ScreenSharingClipboardState =
      if SelectionAcquisition.isScreenSharing(bundleID), diagnostics.role == "AXSharedScreen" {
        PasteService.screenSharingSharedClipboardState(
          pid: target.processIdentifier, bundleURL: target.bundleURL)
      } else {
        .unreadable
      }

    let snapshot = ManualPasteFocusSnapshot(
      element: element,
      window: window,
      diagnostics: diagnostics,
      roleIsTextField: isTextField,
      windowIdentifier: windowID)
    let plan = resolve(
      targetBundleID: bundleID,
      elementPresent: element != nil,
      roleIsTextField: isTextField,
      focusRole: diagnostics.role,
      focusSubrole: diagnostics.subrole,
      focusSubroleRead: diagnostics.subroleRead,
      capturedWindowIdentifier: windowID,
      restoreClipboard: restoreClipboard,
      markTransient: markTransient,
      remoteDesktopPasteMode: remoteDesktopPasteMode,
      screenSharingSharedClipboard: screenSharingState)
    return (plan, snapshot)
  }
}
