import Foundation

/// How EnviousWispr pastes into third-party remote desktop and virtual machine clients (#1070).
///
/// Apple Screen Sharing is handled automatically when its own Shared Clipboard is turned on.
/// Third-party remote desktop and VM clients default to `.off` (clipboard-only) so EnviousWispr
/// never fires a keystroke into a guest whose clipboard sharing may be off.
public enum RemoteDesktopPasteMode: String, CaseIterable, Equatable, Sendable, Codable {
  case off = "off"
  case controlV = "control_v"
  case commandV = "command_v"
}

/// Why a delivery ended on the clipboard instead of pasting (#1070).
public enum ClipboardFallbackReason: String, Equatable, Sendable, Codable {
  /// Standard "Copied. Press ⌘V to paste" notice.
  case standard
  /// Shortcut-neutral "Copied. Paste it yourself." notice for remote desktop targets so Windows
  /// and Linux guests are never told to press Command-V (#1070).
  case remoteCopied = "remote_copied"
  /// Apple Screen Sharing's `Edit > Use Shared Clipboard` was confirmed off.
  case screenSharingClipboardOff = "screen_sharing_clipboard_off"
  /// Apple Screen Sharing's `Edit > Use Shared Clipboard` could not be verified (failed closed).
  case screenSharingClipboardUnreadable = "screen_sharing_clipboard_unreadable"
  /// A newer clipboard write took ownership before a deferred fallback could run; suppress "Copied".
  case suppressedByNewerWrite = "suppressed_by_newer_write"
}
