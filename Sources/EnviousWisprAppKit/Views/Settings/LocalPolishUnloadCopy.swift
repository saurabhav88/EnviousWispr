import Foundation

/// #3853: the words of the "Unload polish model after" row on the AI Polish page. One owner, so
/// the row, its Settings Map entry and Settings search read the same.
enum LocalPolishUnloadCopy {
  /// #5537: why the model is stopped after a memory pause. The EG-1 note and the S1-mini card
  /// read the same words.
  static let memoryPaused = LocalizedStringResource(
    "Stopped because your Mac was low on memory. It starts again on a later dictation, when your Mac has enough memory.",
    comment:
      "AI Polish settings, EG-1 and S1-mini: why the on-Mac polish model is stopped after the Mac ran low on memory.")

  static let title = LocalizedStringResource(
    "Unload polish model after",
    comment:
      "AI Polish settings, EG-1 and S1-mini: title of the choice that frees the on-Mac polish model's memory after a time without dictation.")
  static let short = LocalizedStringResource(
    "Frees the polish model's memory when you are not dictating.",
    comment: "AI Polish settings: short line under the unload polish model row.")
  static let help = LocalizedStringResource(
    "Frees the on-Mac polish model's memory after the time you choose. Your next dictation wakes it; the first one may take a moment longer.",
    comment: "AI Polish settings: help behind the question mark on the unload polish model row.")
  static let immediatelyWarning = LocalizedStringResource(
    "“Immediately” waits about 10 seconds after the last use, then frees the polish model. Expect a short wait on the next dictation.",
    comment:
      "AI Polish settings: warning under the unload polish model row when Immediately is chosen.")
}
