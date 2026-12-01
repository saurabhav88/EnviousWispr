import Foundation

/// #5140: `live_preview.pack_missing` sends at most one row per absence of a kept language per app
/// run. The language is re-armed when a sheet read sees it present again or an admitted download
/// of it ends, so a second loss is still seen.
/// TelemetryService owns one value. An observation while usage capture is off is not remembered,
/// so the same language still reports once capture is on (the `SettingsHelpCaptureBudget` shape).
struct LivePreviewMissingBudget {
  private var reported: Set<String> = []

  mutating func admit(tag: String, captureAvailable: Bool) -> Bool {
    guard captureAvailable else { return false }
    return reported.insert(tag).inserted
  }

  mutating func rearm(tag: String) { reported.remove(tag) }

  /// One sheet read's full missing list: every reported language not in it is present again.
  mutating func keepOnly(missing: Set<String>) { reported.formIntersection(missing) }
}
