@testable import EnviousWisprServices
import Foundation
import Testing

/// #5140: the language download rows' shape, and the once-per-run limit on missing rows.
@Suite("Live Preview language download telemetry", .tags(.observabilityContract))
@MainActor
struct LivePreviewPackTelemetryTests {
  @Test("A missing row is admitted once per language per run, and never while capture is off")
  func missingBudget() {
    var budget = LivePreviewMissingBudget()
    let sightings = [("fr-FR", false), ("fr-FR", true), ("fr-FR", true), ("de-DE", true)]
    let admitted = sightings.map { budget.admit(tag: $0.0, captureAvailable: $0.1) }
    #expect(admitted == [false, true, false, true], "an off sighting spends nothing")
    budget.rearm(tag: "fr-FR")
    let rearmed = budget.admit(tag: "fr-FR", captureAvailable: true)
    #expect(rearmed, "a re-download re-arms it")
    budget.keepOnly(missing: [])
    let seenPresent = budget.admit(tag: "fr-FR", captureAvailable: true)
    #expect(seenPresent, "a read that sees it present re-arms it")
  }

  #if DEBUG  // testEventHook and CapturedTelemetryEvent exist only in Debug builds
  @Test("An install row carries counts and a closed error identity, never the error's message")
  func installProperties() {
    @MainActor final class Box {
      var events: [CapturedTelemetryEvent] = []
      var keys: [Set<String>] = []
    }
    let box = Box()
    let lane = PostHogLane(
      label: "test.pack-telemetry", sdk: .init(capture: { _, _, _ in }, flush: {}), clock: { Date() })
    let service = TelemetryService(takeStages: TakeStageLedger(), postHogLane: lane)
    service.testEventHook = { event in MainActor.assumeIsolated { box.events.append(event) } }
    service.testRawPropertiesHook = { _, props in
      let keys = Set(props.keys)
      MainActor.assumeIsolated { box.keys.append(keys) }
    }
    let error = NSError(
      domain: "SFSpeechErrorDomain", code: 7,
      userInfo: [NSLocalizedDescriptionKey: "/Users/someone/Library/fr-FR.asset failed"])
    service.livePreviewPackInstall(
      surface: "meeting", language: "fr-FR", outcome: "failed", keptCount: 1, keptLimit: 4,
      error: error)
    service.livePreviewPackInstall(
      surface: "dictation", language: "de-DE", outcome: "refused_busy", keptCount: nil,
      keptLimit: nil, error: nil)
    let rows = box.events.filter { $0.name == "live_preview.pack_install" }
    #expect(rows.map(\.stringProps) == [
      ["surface": "meeting", "language": "fr-FR", "outcome": "failed", "error_domain": "speech"],
      ["surface": "dictation", "language": "de-DE", "outcome": "refused_busy"],
    ])
    #expect(rows.map(\.intProps) == [["kept_count": 1, "kept_limit": 4, "error_code": 7], [:]])
    // Every key the SDK receives, whatever its type: no message, userInfo or path can ride along.
    #expect(box.keys == [
      ["surface", "language", "outcome", "kept_count", "kept_limit", "error_domain", "error_code"],
      ["surface", "language", "outcome"],
    ])
  }
  #endif
}
