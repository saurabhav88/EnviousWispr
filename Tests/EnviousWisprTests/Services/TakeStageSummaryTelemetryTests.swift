import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprServices

/// #2958: the record-start VAD boundaries (#1780) no longer emit PostHog rows; they
/// write the take's summary, and `dictation.terminal` carries it as `vad_*` fields.
///
/// This suite is the WIRE contract for that fold, read through the DEBUG hook that is
/// derived from the real terminal payload. It replaces the per-marker schema freeze
/// (`RecordStartTelemetryServiceTests`) and the per-marker `take_id` contract
/// (`VADMarkerTakeIDTelemetryTests`), both of which asserted rows that no longer exist.
///
/// `.serialized` because `testEventHook` is process-global and the ledger inside
/// `TelemetryService.shared` is shared state; concurrent suites would cross-capture.
#if DEBUG
  @MainActor
  @Suite(
    "dictation.terminal carries the record-start summary (#2958)",
    .serialized, .tags(.observabilityContract))
  struct TakeStageSummaryTelemetryTests {

    private static let takeA = "9F2C1D84-6B3A-4E07-9C51-0A7D2E6F1B33"
    private static let takeB = "0C4E7A21-11D2-4B8F-9E63-7A5B1C9D2E44"

    private final class EventBox: @unchecked Sendable {
      private let lock = NSLock()
      private var stored: [CapturedTelemetryEvent] = []
      func append(_ event: CapturedTelemetryEvent) { lock.withLock { stored.append(event) } }
      var events: [CapturedTelemetryEvent] { lock.withLock { stored } }
    }

    /// Captures exactly the events emitted inside `body`, then always restores the
    /// global hook so a failure cannot leak into a sibling suite.
    private func capture(_ body: () -> Void) -> [CapturedTelemetryEvent] {
      let box = EventBox()
      TelemetryService.shared.testEventHook = { event in box.append(event) }
      defer { TelemetryService.shared.testEventHook = nil }
      body()
      return box.events
    }

    private func terminal(_ events: [CapturedTelemetryEvent], take: String) throws
      -> CapturedTelemetryEvent
    {
      try #require(
        events.first { $0.name == "dictation.terminal" && $0.stringProps["take_id"] == take },
        "expected one terminal for \(take); saw \(events.map(\.name))")
    }

    private static func emitAllThree(takeID: String?) {
      TelemetryService.shared.dictationVADPreparationCompleted(
        backend: "parakeet", inputRoute: "built_in_mic", ready: true, modelReused: false,
        takeID: takeID)
      TelemetryService.shared.dictationFirstVADChunkStarted(
        backend: "parakeet", inputRoute: "built_in_mic", monitorToFirstChunkMs: 12.5,
        takeID: takeID)
      TelemetryService.shared.dictationFirstVADChunkCompleted(
        backend: "parakeet", inputRoute: "built_in_mic", chunkProcessingLatencyMs: 3.25,
        shouldStop: false, takeID: takeID)
    }

    @Test("the three markers emit no rows of their own")
    func markersEmitNothing() {
      let events = capture {
        TelemetryService.shared.dictationStarted(
          takeID: Self.takeA, backend: "parakeet", model: nil)
        Self.emitAllThree(takeID: Self.takeA)
      }
      #expect(events.map(\.name) == ["dictation.started"])
      _ = TelemetryService.shared.takeStages.close(takeID: Self.takeA)
    }

    @Test("a take that reached every boundary carries all eight vad_* fields on its terminal")
    func fullSummaryOnTerminal() throws {
      let events = capture {
        TelemetryService.shared.dictationStarted(
          takeID: Self.takeA, backend: "parakeet", model: nil)
        Self.emitAllThree(takeID: Self.takeA)
        TelemetryService.shared.dictationTerminal(
          takeID: Self.takeA, backend: "parakeet", result: "completed", reason: nil, model: nil)
      }
      let e = try terminal(events, take: Self.takeA)
      #expect(e.stringProps["vad_stage_reached"] == "first_chunk_completed")
      #expect(e.stringProps["vad_backend"] == "parakeet")
      #expect(e.stringProps["vad_input_route"] == "built_in_mic")
      #expect(e.boolProps["vad_ready"] == true)
      #expect(e.boolProps["vad_model_reused"] == false)
      #expect(e.doubleProps["vad_monitor_to_first_chunk_ms"] == 12.5)
      #expect(e.doubleProps["vad_first_chunk_latency_ms"] == 3.25)
      #expect(e.boolProps["vad_first_chunk_should_stop"] == false)
    }

    @Test("a take that ended before any boundary reports stage none and no boundary fields")
    func earlyTerminalReportsNone() throws {
      let events = capture {
        TelemetryService.shared.dictationStarted(
          takeID: Self.takeA, backend: "parakeet", model: nil)
        TelemetryService.shared.dictationTerminal(
          takeID: Self.takeA, backend: "parakeet", result: "failed", reason: "no_microphone_found",
          model: nil)
      }
      let e = try terminal(events, take: Self.takeA)
      #expect(e.stringProps["vad_stage_reached"] == "none")
      #expect(e.stringProps["vad_backend"] == nil)
      #expect(e.boolProps["vad_ready"] == nil)
      #expect(e.doubleProps["vad_monitor_to_first_chunk_ms"] == nil)
    }

    @Test(
      "a take that stopped after first_chunk_started localises there and omits the completed fields"
    )
    func partialSummaryStopsAtLastBoundary() throws {
      let events = capture {
        TelemetryService.shared.dictationStarted(
          takeID: Self.takeA, backend: "whisper", model: nil)
        TelemetryService.shared.dictationVADPreparationCompleted(
          backend: "whisper", inputRoute: "bluetooth", ready: true, modelReused: true,
          takeID: Self.takeA)
        TelemetryService.shared.dictationFirstVADChunkStarted(
          backend: "whisper", inputRoute: "bluetooth", monitorToFirstChunkMs: 40,
          takeID: Self.takeA)
        TelemetryService.shared.dictationTerminal(
          takeID: Self.takeA, backend: "whisper", result: "cancelled", reason: nil, model: nil)
      }
      let e = try terminal(events, take: Self.takeA)
      #expect(e.stringProps["vad_stage_reached"] == "first_chunk_started")
      #expect(e.boolProps["vad_model_reused"] == true)
      #expect(e.doubleProps["vad_monitor_to_first_chunk_ms"] == 40)
      #expect(e.doubleProps["vad_first_chunk_latency_ms"] == nil)
      #expect(e.boolProps["vad_first_chunk_should_stop"] == nil)
    }

    @Test("a terminal for a take that was never accepted carries no summary at all")
    func unopenedTakeHasNoSummary() throws {
      let events = capture {
        Self.emitAllThree(takeID: Self.takeA)
        TelemetryService.shared.dictationTerminal(
          takeID: Self.takeA, backend: "parakeet", result: "completed", reason: nil, model: nil)
      }
      let e = try terminal(events, take: Self.takeA)
      #expect(
        e.stringProps["vad_stage_reached"] == nil,
        "absence must mean no summary, never a fabricated none")
      #expect(e.stringProps["vad_backend"] == nil)
    }

    @Test("a marker with no take key writes nothing")
    func nilTakeKeyWritesNothing() throws {
      let events = capture {
        TelemetryService.shared.dictationStarted(
          takeID: Self.takeA, backend: "parakeet", model: nil)
        Self.emitAllThree(takeID: nil)
        TelemetryService.shared.dictationTerminal(
          takeID: Self.takeA, backend: "parakeet", result: "completed", reason: nil, model: nil)
      }
      let e = try terminal(events, take: Self.takeA)
      #expect(e.stringProps["vad_stage_reached"] == "none")
      #expect(e.stringProps["vad_backend"] == nil)
    }

    @Test("overlapping takes keep independent summaries, and A's late terminal still finds its own")
    func overlappingTakesAreIndependent() throws {
      let events = capture {
        TelemetryService.shared.dictationStarted(
          takeID: Self.takeA, backend: "parakeet", model: nil)
        TelemetryService.shared.dictationVADPreparationCompleted(
          backend: "parakeet", inputRoute: "built_in_mic", ready: true, modelReused: false,
          takeID: Self.takeA)
        // Take B is accepted before A reports its ending.
        TelemetryService.shared.dictationStarted(
          takeID: Self.takeB, backend: "whisper", model: nil)
        Self.emitAllThree(takeID: Self.takeB)
        TelemetryService.shared.dictationTerminal(
          takeID: Self.takeA, backend: "parakeet", result: "cancelled", reason: nil, model: nil)
        TelemetryService.shared.dictationTerminal(
          takeID: Self.takeB, backend: "whisper", result: "completed", reason: nil, model: nil)
      }
      let a = try terminal(events, take: Self.takeA)
      let b = try terminal(events, take: Self.takeB)
      #expect(a.stringProps["vad_stage_reached"] == "prepared")
      #expect(a.doubleProps["vad_first_chunk_latency_ms"] == nil)
      #expect(b.stringProps["vad_stage_reached"] == "first_chunk_completed")
      #expect(b.doubleProps["vad_first_chunk_latency_ms"] == 3.25)
    }

    // MARK: - #3111 polish_language_hint

    @Test(
      "#3111 the EG-1 language hint rides the take's own terminal; overlapping takes stay apart")
    func polishLanguageHintFoldsOntoItsTake() throws {
      let events = capture {
        TelemetryService.shared.dictationStarted(
          takeID: Self.takeA, backend: "parakeet", model: nil)
        TelemetryService.shared.dictationStarted(
          takeID: Self.takeB, backend: "parakeet", model: nil)
        TelemetryService.shared.recordPolishLanguageHint(takeID: Self.takeA, hint: "named")
        TelemetryService.shared.recordPolishLanguageHint(takeID: Self.takeB, hint: "conflict")
        TelemetryService.shared.recordTakeMemoryPressure(takeID: Self.takeA, level: "warning")
        TelemetryService.shared.dictationTerminal(
          takeID: Self.takeB, backend: "parakeet", result: "completed", reason: nil, model: nil)
        TelemetryService.shared.dictationTerminal(
          takeID: Self.takeA, backend: "parakeet", result: "completed", reason: nil, model: nil)
      }
      #expect(try terminal(events, take: Self.takeA).stringProps["polish_language_hint"] == "named")
      #expect(try terminal(events, take: Self.takeA).stringProps["memory_pressure"] == "warning")
      #expect(try terminal(events, take: Self.takeB).stringProps["memory_pressure"] == nil)
      #expect(
        try terminal(events, take: Self.takeB).stringProps["polish_language_hint"] == "conflict")
      #expect(events.filter { $0.name == "dictation.terminal" }.count == 2, "no extra rows")
    }

    // MARK: - #3438 polish_setup_problem

    @Test(
      "#3438 a confirmed setup problem rides the take's own terminal; overlapping takes stay apart")
    func polishSetupProblemFoldsOntoItsTake() throws {
      let events = capture {
        TelemetryService.shared.dictationStarted(
          takeID: Self.takeA, backend: "parakeet", model: nil)
        TelemetryService.shared.dictationStarted(
          takeID: Self.takeB, backend: "parakeet", model: nil)
        TelemetryService.shared.recordPolishSetupProblem(takeID: Self.takeA, tag: .cloudKeyMissing)
        TelemetryService.shared.dictationTerminal(
          takeID: Self.takeB, backend: "parakeet", result: "completed", reason: nil, model: nil)
        TelemetryService.shared.dictationTerminal(
          takeID: Self.takeA, backend: "parakeet", result: "completed", reason: nil, model: nil)
      }
      #expect(
        try terminal(events, take: Self.takeA).stringProps["polish_setup_problem"]
          == "cloud_key_missing")
      // No fabricated "none": a take with no confirmed problem carries no field at all.
      #expect(try terminal(events, take: Self.takeB).stringProps["polish_setup_problem"] == nil)
      #expect(events.filter { $0.name == "dictation.terminal" }.count == 2, "no extra rows")
    }

    // MARK: - #4841 silent-mic notice

    @Test("#4841 the highest accepted silent-mic level and a recovery clear ride the take's own terminal")
    func silentMicNoticeFoldsOntoItsTake() throws {
      let events = capture {
        TelemetryService.shared.dictationStarted(
          takeID: Self.takeA, backend: "parakeet", model: nil)
        TelemetryService.shared.dictationStarted(
          takeID: Self.takeB, backend: "whisper", model: nil)
        TelemetryService.shared.recordSilentMicNotice(takeID: Self.takeA, strong: false)
        TelemetryService.shared.recordSilentMicNotice(takeID: Self.takeA, strong: true)
        // A later calm (after recovery) never lowers the recorded highest level.
        TelemetryService.shared.recordSilentMicNotice(takeID: Self.takeA, strong: false)
        TelemetryService.shared.recordSilentMicCleared(takeID: Self.takeA)
        TelemetryService.shared.recordSilentMicNotice(takeID: Self.takeB, strong: true)
        TelemetryService.shared.dictationTerminal(
          takeID: Self.takeB, backend: "whisper", result: "completed", reason: nil, model: nil)
        TelemetryService.shared.dictationTerminal(
          takeID: Self.takeA, backend: "parakeet", result: "completed", reason: nil, model: nil)
      }
      let a = try terminal(events, take: Self.takeA)
      let b = try terminal(events, take: Self.takeB)
      #expect(a.stringProps["silent_mic_notice"] == "strong")
      #expect(a.boolProps["silent_mic_cleared"] == true)
      // Strong at stop: shown, never cleared by sound.
      #expect(b.stringProps["silent_mic_notice"] == "strong")
      #expect(b.boolProps["silent_mic_cleared"] == false)
      #expect(events.filter { $0.name == "dictation.terminal" }.count == 2, "no extra rows")
    }

    @Test("#4841 a take with no notice reads none; a write with no open entry records nothing")
    func silentMicNoticeAbsentAndMissingEntry() throws {
      let events = capture {
        TelemetryService.shared.dictationStarted(
          takeID: Self.takeA, backend: "parakeet", model: nil)
        // Never opened: the write lands nowhere and creates no row.
        TelemetryService.shared.recordSilentMicNotice(takeID: Self.takeB, strong: true)
        TelemetryService.shared.dictationTerminal(
          takeID: Self.takeA, backend: "parakeet", result: "completed", reason: nil, model: nil)
        TelemetryService.shared.dictationTerminal(
          takeID: Self.takeB, backend: "parakeet", result: "completed", reason: nil, model: nil)
      }
      let a = try terminal(events, take: Self.takeA)
      let b = try terminal(events, take: Self.takeB)
      #expect(a.stringProps["silent_mic_notice"] == "none")
      #expect(a.boolProps["silent_mic_cleared"] == false)
      // No summary for B (never accepted): both fields are omitted, not fabricated.
      #expect(b.stringProps["silent_mic_notice"] == nil)
      #expect(b.boolProps["silent_mic_cleared"] == nil)
    }

    @Test("#3988 a recovery take's terminal names the stop and its own polish result; others carry none")
    func outsideStopRecoveryFoldsOntoItsTake() throws {
      let takeC = "5B1E2C3D-4F50-4617-8A9B-0C1D2E3F4A55"
      let events = capture {
        for take in [Self.takeA, Self.takeB, takeC] {
          TelemetryService.shared.dictationStarted(takeID: take, backend: "parakeet", model: nil)
        }
        TelemetryService.shared.recordOutsideStopRecovery(
          takeID: Self.takeA, engine: "egOne", generation: 4, memoryPressure: "critical",
          polishResult: "polished")
        TelemetryService.shared.recordOutsideStopRecovery(
          takeID: Self.takeB, engine: "s1Mini", generation: 2, memoryPressure: "unknown",
          polishResult: "skippedSilently")
        for take in [Self.takeA, Self.takeB, takeC] {
          TelemetryService.shared.dictationTerminal(
            takeID: take, backend: "parakeet", result: "completed", reason: nil, model: nil)
        }
      }
      let a = try terminal(events, take: Self.takeA)
      #expect(a.stringProps["outside_stop_engine"] == "egOne")
      #expect(a.intProps["outside_stop_generation"] == 4)
      #expect(a.stringProps["outside_stop_memory_pressure"] == "critical")
      #expect(a.stringProps["outside_stop_polish_result"] == "polished")
      let b = try terminal(events, take: Self.takeB)
      #expect(b.stringProps["outside_stop_polish_result"] == "skippedSilently")
      #expect(b.stringProps["outside_stop_engine"] == "s1Mini")
      let c = try terminal(events, take: takeC)
      for key in [
        "outside_stop_engine", "outside_stop_memory_pressure", "outside_stop_polish_result",
      ] {
        #expect(c.stringProps[key] == nil, "an ordinary take carries no \(key)")
      }
      #expect(c.intProps["outside_stop_generation"] == nil)
      #expect(events.filter { $0.name == "dictation.terminal" }.count == 3, "no extra rows")
    }

    @Test(
      "#5416 #5606 headset facts and the final silence share their own take's row, no other row")
    func fastBluetoothFoldsOntoItsTake() throws {
      let facts = FastBluetoothTerminalFacts(
        support: "ready", on: true, ready: false, switches: 2, start: "low_rate",
        giveBack: "restored", kind: "two_way", model: "2027")
      var accepted: [Bool] = []
      let events = capture {
        for take in [Self.takeA, Self.takeB] {
          TelemetryService.shared.dictationStarted(takeID: take, backend: "parakeet", model: nil)
        }
        accepted.append(TelemetryService.shared.recordFastBluetooth(takeID: Self.takeA, facts: facts))
        TelemetryService.shared.recordFinalSilence(
          takeID: Self.takeA, startMs: 3000, lengthMs: 7000)
        for take in [Self.takeA, Self.takeB] {
          TelemetryService.shared.dictationTerminal(
            takeID: take, backend: "parakeet", result: "completed", reason: nil, model: nil)
        }
        accepted.append(TelemetryService.shared.recordFastBluetooth(takeID: Self.takeA, facts: facts))
      }
      #expect(accepted == [true, false])
      let a = try terminal(events, take: Self.takeA)
      let words = [
        "support": "ready", "start": "low_rate", "return": "restored", "kind": "two_way",
        "model": "2027",
      ]
      for (key, value) in words { #expect(a.stringProps["fast_bluetooth_" + key] == value) }
      #expect(a.boolProps["fast_bluetooth_on"] == true)
      #expect(a.boolProps["fast_bluetooth_ready"] == false)
      #expect(a.intProps["fast_bluetooth_switches"] == 2)
      #expect(a.intProps["silent_mic_start_ms"] == 3000)
      #expect(a.intProps["silent_mic_length_ms"] == 7000)
      let b = try terminal(events, take: Self.takeB)
      let names = [b.stringProps.keys.map { $0 }, b.boolProps.keys.map { $0 }, b.intProps.keys.map { $0 }]
      #expect(names.joined().allSatisfy { !$0.hasPrefix("fast_bluetooth") })
      #expect(b.intProps.keys.allSatisfy { !$0.hasPrefix("silent_mic") })
    }

    @Test(
      "#3438 a setup problem recorded after the terminal, or for an unopened take, writes nothing")
    func polishSetupProblemNeedsAnOpenTake() throws {
      let events = capture {
        TelemetryService.shared.dictationStarted(
          takeID: Self.takeA, backend: "parakeet", model: nil)
        TelemetryService.shared.dictationTerminal(
          takeID: Self.takeA, backend: "parakeet", result: "completed", reason: nil, model: nil)
        TelemetryService.shared.recordPolishSetupProblem(
          takeID: Self.takeA, tag: .localNotDownloaded)
        TelemetryService.shared.recordPolishSetupProblem(
          takeID: Self.takeB, tag: .localNotDownloaded)
      }
      #expect(try terminal(events, take: Self.takeA).stringProps["polish_setup_problem"] == nil)
      #expect(TelemetryService.shared.takeStages.close(takeID: Self.takeA) == nil)
      #expect(TelemetryService.shared.takeStages.close(takeID: Self.takeB) == nil)
    }

    @Test("#3111 no hint recorded, or recorded for a closed take: the terminal carries none")
    func polishLanguageHintAbsentUnlessRecordedOnAnOpenTake() throws {
      let events = capture {
        TelemetryService.shared.dictationStarted(
          takeID: Self.takeA, backend: "parakeet", model: nil)
        TelemetryService.shared.dictationTerminal(
          takeID: Self.takeA, backend: "parakeet", result: "completed", reason: nil, model: nil)
        // Late: the take already closed, so this must write nothing and reopen nothing.
        TelemetryService.shared.recordPolishLanguageHint(takeID: Self.takeA, hint: "named")
        // Never opened.
        TelemetryService.shared.recordPolishLanguageHint(takeID: Self.takeB, hint: "named")
      }
      #expect(try terminal(events, take: Self.takeA).stringProps["polish_language_hint"] == nil)
      #expect(TelemetryService.shared.takeStages.close(takeID: Self.takeA) == nil)
      #expect(TelemetryService.shared.takeStages.close(takeID: Self.takeB) == nil)
    }

    @Test("a late marker after the terminal cannot reopen the take")
    func lateMarkerAfterTerminalIsIgnored() throws {
      TelemetryService.shared.dictationStarted(takeID: Self.takeA, backend: "parakeet", model: nil)
      TelemetryService.shared.dictationTerminal(
        takeID: Self.takeA, backend: "parakeet", result: "completed", reason: nil, model: nil)
      Self.emitAllThree(takeID: Self.takeA)
      #expect(TelemetryService.shared.takeStages.close(takeID: Self.takeA) == nil)
    }

    @Test("the stage only moves forward: a repeated earlier boundary never demotes it")
    func stageIsMonotonic() throws {
      let events = capture {
        TelemetryService.shared.dictationStarted(
          takeID: Self.takeA, backend: "parakeet", model: nil)
        Self.emitAllThree(takeID: Self.takeA)
        TelemetryService.shared.dictationVADPreparationCompleted(
          backend: "parakeet", inputRoute: "built_in_mic", ready: false, modelReused: true,
          takeID: Self.takeA)
        TelemetryService.shared.dictationTerminal(
          takeID: Self.takeA, backend: "parakeet", result: "completed", reason: nil, model: nil)
      }
      let e = try terminal(events, take: Self.takeA)
      #expect(e.stringProps["vad_stage_reached"] == "first_chunk_completed")
    }
  }
#endif

/// The ledger's bound and its refusal rules, tested on a private instance so the
/// capacity case never touches the shared service.
@Suite("TakeStageLedger (#2958)", .tags(.observabilityContract))
struct TakeStageLedgerTests {

  @Test("the oldest open take is evicted past capacity and renders no summary")
  func evictsOldestPastCapacity() {
    let ledger = TakeStageLedger(capacity: 2)
    ledger.open(takeID: "A")
    ledger.open(takeID: "B")
    ledger.open(takeID: "C")
    #expect(ledger.openCount == 2)
    #expect(ledger.close(takeID: "A") == nil, "A was evicted, not closed")
    #expect(ledger.close(takeID: "B") != nil)
    #expect(ledger.close(takeID: "C") != nil)
  }

  @Test("an update for an unknown take writes nothing and says so")
  func updateUnknownTakeRefuses() {
    let ledger = TakeStageLedger(capacity: 2)
    #expect(ledger.update(takeID: "ghost") { $0.stageReached = .prepared } == false)
    #expect(ledger.openCount == 0)
  }

  @Test("close consumes: the second close of the same take returns nil")
  func closeConsumesOnce() {
    let ledger = TakeStageLedger(capacity: 2)
    ledger.open(takeID: "A")
    #expect(ledger.close(takeID: "A") != nil)
    #expect(ledger.close(takeID: "A") == nil)
  }

  @Test("reopening a take resets its summary")
  func reopenResets() {
    let ledger = TakeStageLedger(capacity: 2)
    ledger.open(takeID: "A")
    ledger.update(takeID: "A") { $0.stageReached = .firstChunkCompleted }
    ledger.open(takeID: "A")
    #expect(ledger.close(takeID: "A")?.stageReached == TakeStageSummary.Stage.none)
  }

  /// #4841: the silent-mic pair is always present on a summary (`none` / false when nothing
  /// was shown), so a take with no warning still reports that it had none.
  @Test("the terminal projection always names the stage and omits unreached boundaries")
  func projectionOmitsUnreached() {
    var summary = TakeStageSummary()
    #expect(
      summary.terminalProperties.keys.sorted()
        == ["silent_mic_cleared", "silent_mic_notice", "vad_stage_reached"])
    summary.stageReached = .prepared
    summary.backend = "parakeet"
    summary.ready = true
    let keys = summary.terminalProperties.keys.sorted()
    #expect(
      keys == [
        "silent_mic_cleared", "silent_mic_notice", "vad_backend", "vad_ready", "vad_stage_reached",
      ])
  }
}
