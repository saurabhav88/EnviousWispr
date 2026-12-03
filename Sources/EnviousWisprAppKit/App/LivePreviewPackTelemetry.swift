import EnviousWisprLivePreview
import EnviousWisprServices

/// #5140: forwards the language catalogue's reports to PostHog. `EnviousWisprLivePreview` does not
/// depend on `EnviousWisprServices`, so the live catalogue factories pass this sink in.
enum LivePreviewPackTelemetry {
  /// `surface`: `dictation` (the language sheet) or `meeting` (the EnviousMeet live words card).
  static func sink(surface: String) -> @Sendable (PackReport) -> Void {
    { report in
      Task { @MainActor in
        switch report {
        case let .installEnded(tag, outcome, keptCount, keptLimit, error):
          TelemetryService.shared.livePreviewPackInstall(
            surface: surface, language: tag, outcome: outcome.rawValue, keptCount: keptCount,
            keptLimit: keptLimit, error: error)
        case let .keptMissing(tags, keptCount, keptLimit):
          TelemetryService.shared.livePreviewPacksObservedMissing(
            tags, keptCount: keptCount, keptLimit: keptLimit)
        }
      }
    }
  }
}
