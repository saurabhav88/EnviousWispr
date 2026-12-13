/// #5331: why the key paste route (Cmd+V, the `cgevent` tier) did not post, in one closed set.
/// Created where each decision is made and carried to `dictation.completed`
/// (`paste_cgevent_failure`) and the Sentry `paste.outcome` payload. Nil when the key route posted
/// or never ran. Clipboard ownership is reported by its own result, never by this reason.
public enum PasteCGEventFailureReason: String, Sendable, CaseIterable, Equatable {
  /// A Command, Control, Option or Shift read held just before posting.
  case modifiersHeld = "modifiers_held"
  /// A pre-post check (the Screen Sharing focus bounce and its re-checks) refused, and the
  /// clipboard still held our text.
  case prePostAborted = "pre_post_aborted"
  /// The same, but a newer clipboard write replaced our text first.
  case prePostAbortedNewerClipboard = "pre_post_aborted_newer_clipboard"
  /// The event source or the key events could not be created.
  case creationFailed = "creation_failed"
  /// The keyboard layout has no key for "v" (the process-targeted route's key lookup).
  case keyUnavailable = "key_unavailable"
  /// Writing the text to the clipboard before the key press failed.
  case clipboardWriteFailed = "clipboard_write_failed"
  /// The destination window or field could not be confirmed.
  case targetWindowNotConfirmed = "target_window_not_confirmed"
  /// The focused field was lost before posting (a browser address bar included).
  case focusLost = "focus_lost"
  /// The clipboard changed while its contents were saved for restore.
  case clipboardChangedDuringCapture = "clipboard_changed_during_capture"
  /// The take was cancelled while the clipboard was saved for restore.
  case captureCancelled = "capture_cancelled"

  /// The reason for a post-capture suppression label, or nil for any other label.
  package init?(suppression label: String) {
    switch label {
    case "clipboard_changed_during_capture": self = .clipboardChangedDuringCapture
    case "capture_cancelled": self = .captureCancelled
    default: return nil
    }
  }
}

extension ModifierReleaseGate.Receipt {
  /// #5331: `paste_modifier_clear` on `dictation.completed`, the Sentry `paste.outcome` payload
  /// and the diagnostics diary.
  package var telemetryLabel: String {
    switch self {
    case .none: "none"
    case .confirmed: "confirmed"
    case .unconfirmed: "unconfirmed"
    }
  }
}
