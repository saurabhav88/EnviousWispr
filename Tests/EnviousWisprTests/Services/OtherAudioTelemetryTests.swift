import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprServices

// #1413 — the real sink over the real ledger fold: a hold's facts land on ITS
// take's row, a late media settlement updates only that row, a closed take is a
// no-op, and absent timings stay absent. Zero new event names: everything rides
// on the terminal projection.

@MainActor
@Suite("Other audio telemetry", .tags(.observabilityContract))
struct OtherAudioTelemetryTests {
  private func summary(
    holdID: UUID, takeID: String?, media: OtherAudioMediaDisposition = .pending,
    failure: String? = nil
  ) -> OtherAudioTakeSummary {
    OtherAudioTakeSummary(
      mode: "pauseMusic", volume: .notApplied, mute: .notApplied, media: media,
      failure: failure, holdID: holdID, takeID: takeID)
  }

  @Test("Late media updates its own take through the real sink and service")
  func lateMediaKeepsTakeIdentity() throws {
    let ledger = TakeStageLedger()
    let service = TelemetryService(takeStages: ledger)
    let sink = LiveOtherAudioTelemetrySink(telemetry: service)
    let holdA = UUID()
    let holdB = UUID()

    ledger.open(takeID: "A")
    sink.recordTakeSummary(summary(holdID: holdA, takeID: "A"))
    ledger.open(takeID: "B")
    sink.recordTakeSummary(summary(holdID: holdB, takeID: "B"))

    sink.recordMediaSettled(.resumeFailed, holdID: holdA, failure: "resume_failed", route: nil, adapterFailure: nil)

    let a = try #require(ledger.close(takeID: "A")?.otherAudio)
    #expect(a.media == "resume_failed")
    #expect(a.failure == "resume_failed")

    sink.recordMediaSettled(.resumed, holdID: holdB, failure: nil, route: nil, adapterFailure: nil)
    let b = try #require(ledger.close(takeID: "B")?.otherAudio)
    #expect(b.media == "resumed")
    #expect(b.failure == nil)
  }

  @Test("A closed take cannot be revived or redirected to a newer take")
  func closedTakeIsNoOp() throws {
    let ledger = TakeStageLedger()
    let service = TelemetryService(takeStages: ledger)
    let sink = LiveOtherAudioTelemetrySink(telemetry: service)
    let holdA = UUID()
    let holdB = UUID()

    ledger.open(takeID: "A")
    sink.recordTakeSummary(summary(holdID: holdA, takeID: "A"))
    #expect(ledger.close(takeID: "A") != nil)

    ledger.open(takeID: "B")
    sink.recordTakeSummary(summary(holdID: holdB, takeID: "B"))
    sink.recordMediaSettled(.resumeFailed, holdID: holdA, failure: "resume_failed", route: nil, adapterFailure: nil)

    #expect(ledger.openCount == 1)
    let b = try #require(ledger.close(takeID: "B")?.otherAudio)
    #expect(b.media == "pending")
    #expect(b.failure == nil)
    #expect(ledger.close(takeID: "A") == nil)
  }

  @Test("Settlement before its summary cannot change another hold's row")
  func earlySettlementIsIsolated() throws {
    let ledger = TakeStageLedger()
    let service = TelemetryService(takeStages: ledger)
    let sink = LiveOtherAudioTelemetrySink(telemetry: service)

    ledger.open(takeID: "A")
    sink.recordTakeSummary(summary(holdID: UUID(), takeID: "A"))
    sink.recordMediaSettled(.nothingPaused, holdID: UUID(), failure: "consent_denied", route: nil, adapterFailure: nil)

    let a = try #require(ledger.close(takeID: "A")?.otherAudio)
    #expect(a.media == "pending")
    #expect(a.failure == nil)
  }

  @Test("Terminal projection omits absent timings and carries no local correlation")
  func terminalProjection() throws {
    let ledger = TakeStageLedger()
    let service = TelemetryService(takeStages: ledger)
    let sink = LiveOtherAudioTelemetrySink(telemetry: service)

    ledger.open(takeID: "A")
    sink.recordTakeSummary(
      summary(holdID: UUID(), takeID: "A", media: .nothingPaused, failure: "record_failed"))

    let row = try #require(ledger.close(takeID: "A")).terminalProperties
    #expect(
      Set(row.keys)
        == Set([
          "vad_stage_reached", "other_audio_mode", "other_audio_volume", "other_audio_mute",
          "other_audio_media", "other_audio_failure",
          // #4841: always present on a summary.
          "silent_mic_notice", "silent_mic_cleared",
        ]))
    #expect(row["other_audio_failure"] as? String == "record_failed")
    #expect(row["other_audio_media"] as? String == "nothing_paused")
  }

  @Test("v1.1: route and adapter failure are absent until set, then ride the same row")
  func routeFacts() throws {
    let ledger = TakeStageLedger()
    let service = TelemetryService(takeStages: ledger)
    let sink = LiveOtherAudioTelemetrySink(telemetry: service)
    let hold = UUID()

    ledger.open(takeID: "A")
    var pending = summary(holdID: hold, takeID: "A", media: .pending, failure: nil)
    pending.mediaRoute = "adapter"
    sink.recordTakeSummary(pending)
    sink.recordMediaSettled(.sourceChanged, holdID: hold, failure: nil, route: "adapter", adapterFailure: nil)
    let a = try #require(ledger.close(takeID: "A")).terminalProperties
    #expect(a["other_audio_media_route"] as? String == "adapter")
    #expect(a["other_audio_media"] as? String == "source_changed")
    #expect(a["other_audio_adapter_failure"] == nil)

    ledger.open(takeID: "B")
    var fell = summary(holdID: UUID(), takeID: "B", media: .nothingPaused, failure: nil)
    fell.mediaRoute = "scripted"
    fell.adapterFailure = "timeout"
    sink.recordTakeSummary(fell)
    let b = try #require(ledger.close(takeID: "B")).terminalProperties
    #expect(b["other_audio_media_route"] as? String == "scripted")
    #expect(b["other_audio_adapter_failure"] as? String == "timeout")

    ledger.open(takeID: "C")
    let late = UUID()
    sink.recordTakeSummary(summary(holdID: late, takeID: "C", media: .pending, failure: nil))
    sink.recordMediaSettled(.resumed, holdID: late, failure: nil, route: "scripted", adapterFailure: "exit")
    let c = try #require(ledger.close(takeID: "C")).terminalProperties
    #expect(c["other_audio_media_route"] as? String == "scripted", "a late outcome carries the route")
    #expect(c["other_audio_adapter_failure"] as? String == "exit")
  }

  @Test("Writes target exact takeID only; nil takeID writes nothing and never touches newer take")
  func exactTakeIDAndNilGuard() throws {
    let ledger = TakeStageLedger()
    let service = TelemetryService(takeStages: ledger)
    let facts = OtherAudioTerminalFacts(
      mode: "mute", volume: "not_applied", mute: "restored", media: "nothing_paused",
      applyMicros: 0)

    #expect(service.recordOtherAudioTake(facts, takeID: nil) == nil)
    #expect(service.recordOtherAudioTake(facts, takeID: "missing") == nil)
    #expect(ledger.openCount == 0)

    ledger.open(takeID: "A")
    ledger.open(takeID: "B")
    #expect(service.recordOtherAudioTake(facts, takeID: nil) == nil)
    #expect(service.recordOtherAudioTake(facts, takeID: "A") == "A")
    #expect(ledger.close(takeID: "B")?.otherAudio == nil)

    let a = try #require(ledger.close(takeID: "A"))
    #expect(a.otherAudio == facts)
    #expect(a.terminalProperties["other_audio_apply_us"] as? Int == 0)
    #expect(a.terminalProperties["other_audio_restore_us"] == nil)

    service.updateOtherAudioMedia(takeID: "A", media: "resume_failed", failure: "resume_failed")
    #expect(ledger.openCount == 0)
  }

  @Test("Milestone facts publish known fields while keeping unresolved volume/mute absent on wire")
  func knownFactsOmitUnsettledDispositionsAndNeverLeakToNewerTake() throws {
    let ledger = TakeStageLedger()
    let service = TelemetryService(takeStages: ledger)
    let sink = LiveOtherAudioTelemetrySink(telemetry: service)
    let holdA = UUID()

    ledger.open(takeID: "A")
    sink.recordKnownFacts(
      OtherAudioTakeSummary(
        mode: "turnDown", volume: .appliedUnconfirmed, mute: .notApplied, media: .nothingPaused,
        outputTransport: "built_in", recordMicros: 120, holdID: holdA, takeID: "A"))
    sink.recordKnownFacts(
      OtherAudioTakeSummary(
        mode: "turnDown", volume: .applied, mute: .notApplied, media: .nothingPaused,
        outputTransport: "built_in", applyMicros: 340, recordMicros: 120, holdID: holdA, takeID: "A"))

    // Simulate direct kernel cancel closing take A before async restore finishes, while take B opens.
    let closedA = try #require(ledger.close(takeID: "A")).terminalProperties
    #expect(closedA["other_audio_mode"] as? String == "turnDown")
    #expect(closedA["other_audio_output_transport"] as? String == "built_in")
    #expect(closedA["other_audio_record_us"] as? Int == 120)
    #expect(closedA["other_audio_apply_us"] as? Int == 340)
    #expect(closedA["other_audio_volume"] == nil)
    #expect(closedA["other_audio_mute"] == nil)

    ledger.open(takeID: "B")
    sink.recordTakeSummary(
      OtherAudioTakeSummary(
        mode: "turnDown", volume: .restored, mute: .notApplied, media: .nothingPaused,
        outputTransport: "built_in", applyMicros: 340, restoreMicros: 510, recordMicros: 120,
        holdID: holdA, takeID: "A"))
    #expect(ledger.close(takeID: "B")?.otherAudio == nil)
  }
}
