import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprPipeline

// MARK: - KernelLifecycleTelemetrySinkTests (epic #827, PR-4b.2 §11)
//
// Coverage gate for `KernelLifecycleTelemetrySink`. The sink renders each
// `KernelLifecycleEvent` value into byte-identical Sentry / PostHog calls
// (stage / message / category / event name) so PR-4b.4's App cutover
// preserves the telemetry timeline.
//
// All five injected sink seams are closure-recorders so the tests inspect
// emissions directly. The r8 negative tests (`failedCaptureStalledEmitsNothing`
// + `failedNoAudioCapturedEmitsNothing`) lock the skip-not-share invariant:
// the rich `HeartPathTelemetryEmitter` owns those two terminals, and the
// lifecycle sink must NOT emit a duplicate `captureError(.audioCaptureFailed)`
// for them.

@MainActor
@Suite struct KernelLifecycleTelemetrySinkTests {

  // MARK: - Recorder

  @MainActor
  private final class Recorder {
    struct BreadcrumbCall: Equatable {
      let stage: String
      let message: String
      let dataKeys: [String]  // sorted keys — Any-typed values aren't Equatable
    }
    struct RecordingStateCall: Equatable {
      let active: Bool
      let backend: String?
      let isStreaming: Bool?
    }
    struct DictationInvokedCall: Equatable {
      let triggerSource: String
      let inputMode: String
      let targetApp: String?
      /// #1846: the take key that reached PostHog with this event.
      let takeID: String?
    }
    struct CaptureErrorCall: Equatable {
      let category: SentryBreadcrumb.ErrorCategory
      let stage: String
      let errorDescription: String
      let extraKeys: [String]  // sorted — Any-typed values aren't Equatable
    }

    /// #1408: the non-paging `audio.capture_interrupted` counter.
    struct AudioCaptureInterruptedCall: Equatable {
      let cause: String
      let salvageAttempted: Bool
      let salvageSucceeded: Bool
      let terminalState: String
      let backend: String
      /// #1846: the take key that reached PostHog with this event.
      let takeID: String?
    }

    /// #1845: the `audio.vad_gate_no_speech` tally. Optionals are kept optional
    /// on purpose — the whole point of the event is that "we did not measure" and
    /// "we measured exactly zero" must stay distinguishable, so a recorder that
    /// collapsed nil to a default would hide the defect it exists to catch.
    struct VADGateNoSpeechCall: Equatable {
      let backend: String
      let mode: String
      let rawSampleCount: Int
      let peakAudioLevel: Float?
      let wholeBufferRMS: Float?
      let maxWindowRMS: Float?
      let durationMs: Int?
      let effectiveTransport: String?
      let selectedTransport: String?
      let inputSelectionMode: String?
      let inputDeviceKind: String?
      let captureNativeRateHz: Double?
      let captureNativeChannelCount: Int?
      let captureInputChannel: Int?
      let takeID: String?
      let advisoryEligible: Bool
    }

    var breadcrumbs: [BreadcrumbCall] = []
    /// #2550: the raw data dict alongside `breadcrumbs`, whose `dataKeys` only
    /// carries sorted key names (`Any`-typed values aren't `Equatable`). Needed
    /// to assert a specific data VALUE, e.g. `capture.failure_mode`.
    var breadcrumbData: [[String: Any]] = []
    var vadGateNoSpeechCalls: [VADGateNoSpeechCall] = []
    var recordingStates: [RecordingStateCall] = []
    var audioRoutes: [String] = []
    var dictationsInvoked: [DictationInvokedCall] = []
    var modelLoadWedgedBackends: [String] = []
    var captureErrors: [CaptureErrorCall] = []
    var audioCaptureInterruptions: [AudioCaptureInterruptedCall] = []
    var deadMicRecoveries: [DeadMicRecoveryOutcome] = []

    /// #1846: every `updateTakeID` argument in order. `nil` is a REMOVE, so the
    /// element type has to stay optional — collapsing it would erase the one
    /// distinction the seam exists to carry.
    var takeIDUpdates: [String?] = []

    /// #1846: an ORDERED cross-seam log, because the per-seam arrays above can
    /// prove that two things happened but not which happened first. The take key
    /// has to be established BEFORE any emission or a terminal error lands
    /// untagged, and that claim is only checkable against an interleaved record.
    var timeline: [String] = []

    /// #1846: the key that would be on the Sentry scope RIGHT NOW — the last
    /// value written, not the history. Models what a real Sentry event emitted at
    /// this instant would actually carry, which `takeIDUpdates` cannot show: an
    /// ordered list proves the writes happened, never that an error landed inside
    /// the window they open.
    var effectiveTakeID: String?
  }

  // MARK: - Sink construction with recorder seams

  private func makeSink(
    recorder: Recorder,
    backend: ASRBackendType = .parakeet,
    context: KernelSessionContext = KernelSessionContext(),
    telemetryState: KernelTelemetryState = KernelTelemetryState(),
    captureTelemetry: CaptureTelemetryState = CaptureTelemetryState(),
    audioCapture: FakeAudioCapture = FakeAudioCapture()
  ) -> KernelLifecycleTelemetrySink {
    KernelLifecycleTelemetrySink(
      backend: backend,
      audioCapture: audioCapture,
      context: context,
      captureTelemetry: captureTelemetry,
      telemetryState: telemetryState,
      breadcrumb: { stage, message, data in
        expectNoScrubbedNumericBreadcrumbKeys(data, breadcrumb: "\(stage): \(message)")
        recorder.breadcrumbs.append(
          Recorder.BreadcrumbCall(
            stage: stage, message: message,
            dataKeys: (data?.keys.map { $0 } ?? []).sorted()))
        recorder.breadcrumbData.append(data ?? [:])
      },
      updateRecordingState: { active, backend, isStreaming in
        recorder.recordingStates.append(
          Recorder.RecordingStateCall(active: active, backend: backend, isStreaming: isStreaming))
        recorder.timeline.append("recordingState:\(active)")
      },
      // #1846: injected so direct sink tests using this helper do not reach the
      // real Sentry scope.
      updateTakeID: { takeID in
        recorder.effectiveTakeID = takeID
        recorder.takeIDUpdates.append(takeID)
        recorder.timeline.append(takeID.map { "take:set:\($0)" } ?? "take:remove")
      },
      updateAudioRoute: { route in recorder.audioRoutes.append(route) },
      dictationInvoked: { trigger, mode, target, takeID in
        recorder.dictationsInvoked.append(
          Recorder.DictationInvokedCall(
            triggerSource: trigger, inputMode: mode, targetApp: target, takeID: takeID))
      },
      modelLoadWedged: { backend, _ in recorder.modelLoadWedgedBackends.append(backend) },
      vadGateNoSpeech: {
        backend, mode, rawSampleCount, peak, wholeRMS, maxWindowRMS, durationMs,
        effectiveTransport, selectedTransport, inputSelectionMode, deviceKind, nativeRate,
        nativeChannels, inputChannel, takeID, advisoryEligible in
        recorder.vadGateNoSpeechCalls.append(
          Recorder.VADGateNoSpeechCall(
            backend: backend, mode: mode, rawSampleCount: rawSampleCount,
            peakAudioLevel: peak, wholeBufferRMS: wholeRMS, maxWindowRMS: maxWindowRMS,
            durationMs: durationMs, effectiveTransport: effectiveTransport,
            selectedTransport: selectedTransport, inputSelectionMode: inputSelectionMode,
            inputDeviceKind: deviceKind,
            captureNativeRateHz: nativeRate, captureNativeChannelCount: nativeChannels,
            captureInputChannel: inputChannel,
            takeID: takeID, advisoryEligible: advisoryEligible))
        recorder.timeline.append("vadGateNoSpeech")
      },
      captureError: { error, category, stage, extra in
        recorder.captureErrors.append(
          Recorder.CaptureErrorCall(
            category: category, stage: stage, errorDescription: error.localizedDescription,
            extraKeys: (extra?.keys.map { $0 } ?? []).sorted()))
        // #1846: stamp the key that is live AT EMISSION. This is what makes the
        // post-capture window testable — a Sentry error emitted here would carry
        // exactly this value.
        recorder.timeline.append(
          "captureError:\(stage):take:\(recorder.effectiveTakeID ?? "none")")
      },
      // #1408: injected so no test ever reaches the real PostHog SDK
      // (`tests-no-process-global-mutable-delegate`).
      audioCaptureInterrupted: { cause, attempted, succeeded, terminal, backend, _, takeID in
        recorder.audioCaptureInterruptions.append(
          Recorder.AudioCaptureInterruptedCall(
            cause: cause, salvageAttempted: attempted, salvageSucceeded: succeeded,
            terminalState: terminal, backend: backend, takeID: takeID))
        recorder.timeline.append("interruptionCounter:\(terminal)")
      },
      deadMicRecovered: { recorder.deadMicRecoveries.append($0) })
  }

  // MARK: - Per-event byte-identical event identity

  @Test(".pipelineStartingUp emits the 'Pipeline starting up' breadcrumb (Pass 2 #1)")
  func pipelineStartingUpEmission() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.pipelineStartingUp)
    #expect(
      recorder.breadcrumbs == [
        .init(stage: "pipeline", message: "Pipeline starting up", dataKeys: ["backend"])
      ])
    #expect(recorder.captureErrors.isEmpty)
  }

  @Test(".modelLoading emits the TP:365 'Model loading' breadcrumb")
  func modelLoadingEmission() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.modelLoading)
    #expect(
      recorder.breadcrumbs == [
        .init(stage: "asr", message: "Model loading", dataKeys: ["backend"])
      ])
    #expect(recorder.captureErrors.isEmpty)
  }

  @Test(".recordingCommitted(streaming: false) emits batch-mode telemetry")
  func recordingCommittedBatchEmission() {
    let recorder = Recorder()
    let context = KernelSessionContext()
    context.config = .testDefault(inputMode: .pushToTalk, triggerSource: .pttHotkey)
    let sink = makeSink(recorder: recorder, context: context)
    sink.emit(.recordingCommitted(isStreaming: false))
    #expect(
      recorder.dictationsInvoked == [
        // takeID nil: this test constructs a bare KernelTelemetryState with no
        // session, so there is genuinely no take to name (#1846).
        .init(triggerSource: "ptt_hotkey", inputMode: "pushToTalk", targetApp: nil, takeID: nil)
      ])
    // Breadcrumb data dict carries both `backend` and `streaming` keys —
    // mirrors old TP:548-551.
    #expect(
      recorder.breadcrumbs == [
        .init(
          stage: "recording", message: "Recording started",
          dataKeys: ["backend", "streaming"].sorted())
      ])
    #expect(
      recorder.recordingStates == [
        .init(active: true, backend: "parakeet", isStreaming: false)
      ])
    #expect(recorder.audioRoutes == ["fake"])
  }

  @Test(".recordingCommitted(streaming: true) threads the streaming flag (Codex review #11 r2)")
  func recordingCommittedStreamingEmission() {
    let recorder = Recorder()
    let context = KernelSessionContext()
    context.config = .testDefault()
    let sink = makeSink(recorder: recorder, context: context)
    sink.emit(.recordingCommitted(isStreaming: true))
    // Both the breadcrumb data and updateRecordingState must carry the
    // real streaming flag (the bug the earlier draft had — hardcoding false
    // would misreport every streaming session as batch).
    #expect(
      recorder.recordingStates == [
        .init(active: true, backend: "parakeet", isStreaming: true)
      ])
  }

  @Test(".recordingStopped emits the TP:671 breadcrumb + updateRecordingState(false)")
  func recordingStoppedEmission() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.recordingStopped)
    // Fixer item #4 restored OLD-TP:671's sample count payload; production now
    // emits the exact `sample_count` key with the recording-stopped breadcrumb.
    #expect(
      recorder.breadcrumbs == [
        .init(stage: "recording", message: "Recording stopped", dataKeys: ["sample_count"])
      ])
    #expect(
      recorder.recordingStates == [
        .init(active: false, backend: nil, isStreaming: nil)
      ])
  }

  @Test(".transcriptionStarted emits the TP:827 'Transcription started' breadcrumb")
  func transcriptionStartedEmission() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.transcriptionStarted)
    // Fixer item #4 restored OLD-TP:827-832's mode payload so production can
    // distinguish streaming ASR from batch ASR in the breadcrumb.
    #expect(
      recorder.breadcrumbs == [
        .init(stage: "asr", message: "Transcription started", dataKeys: ["backend", "mode"])
      ])
  }

  @Test(".asrCompleted emits the TP:922 'ASR completed' breadcrumb")
  func asrCompletedEmission() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.asrCompleted)
    // Round 2 item #10 restored OLD-TP:922-935's `duration_s`, `char_count`,
    // `mode`, `language` fields. Sink now emits the full sorted key set.
    #expect(
      recorder.breadcrumbs == [
        .init(
          stage: "asr", message: "ASR completed",
          dataKeys: ["backend", "char_count", "duration_s", "language", "mode"])
      ])
  }

  @Test(".asrCompleted carries the 'incremental' key when Whisper set it (Pass 2 r2 #B1)")
  func asrCompletedCarriesIncrementalWhenSet() {
    let recorder = Recorder()
    let state = KernelTelemetryState()
    state.asrCompletedTelemetry = KernelASRCompletedTelemetry(
      durationSeconds: 0.3, charCount: 5, mode: "batch", language: "en",
      incrementalAccepted: true)
    let sink = makeSink(recorder: recorder, backend: .whisper, telemetryState: state)
    sink.emit(.asrCompleted)
    // Parity with OLD `WhisperKitPipeline.swift:1049-1052` — the breadcrumb
    // distinguishes accepted incremental output from batch fallback.
    #expect(
      recorder.breadcrumbs == [
        .init(
          stage: "asr", message: "ASR completed",
          dataKeys: ["backend", "char_count", "duration_s", "incremental", "language", "mode"])
      ])
  }

  @Test(".asrCompleted omits 'incremental' when nil (Parakeet path, Pass 2 r2 #B1)")
  func asrCompletedOmitsIncrementalWhenNil() {
    let recorder = Recorder()
    let state = KernelTelemetryState()
    state.asrCompletedTelemetry = KernelASRCompletedTelemetry(
      durationSeconds: 0.3, charCount: 5, mode: "batch", language: "en")
    let sink = makeSink(recorder: recorder, telemetryState: state)
    sink.emit(.asrCompleted)
    #expect(
      recorder.breadcrumbs == [
        .init(
          stage: "asr", message: "ASR completed",
          dataKeys: ["backend", "char_count", "duration_s", "language", "mode"])
      ])
  }

  @Test(".asrCompleted carries tail and numeric alignment measurements (#950, #4500)")
  func asrCompletedCarriesTailKeysWhenDropped() {
    let recorder = Recorder()
    let state = KernelTelemetryState()
    state.asrCompletedTelemetry = KernelASRCompletedTelemetry(
      durationSeconds: 0.3, charCount: 5, mode: "batch", language: "en",
      droppedTailMs: 250, tailHadEnergy: true,
      asrLastTokenEndMs: 640, asrLastTokenGapMs: 0)
    let sink = makeSink(recorder: recorder, telemetryState: state)
    sink.emit(.asrCompleted)
    #expect(
      recorder.breadcrumbs == [
        .init(
          stage: "asr", message: "ASR completed",
          dataKeys: [
            "asr_last_alignment_end_ms", "asr_trailing_gap_ms", "backend", "char_count",
            "duration_s", "language", "mode", "tail_dropped_ms", "tail_had_energy",
          ])
      ])
    #expect(recorder.breadcrumbData.first?["asr_last_alignment_end_ms"] as? Int == 640)
    #expect(recorder.breadcrumbData.first?["asr_trailing_gap_ms"] as? Int == 0)
  }

  @Test(".asrCompleted carries tail_dropped_ms=0 but omits tail_had_energy when no tail (#950)")
  func asrCompletedCarriesZeroDropOmitsEnergy() {
    let recorder = Recorder()
    let state = KernelTelemetryState()
    state.asrCompletedTelemetry = KernelASRCompletedTelemetry(
      durationSeconds: 0.3, charCount: 5, mode: "batch", language: "en",
      droppedTailMs: 0, tailHadEnergy: nil, asrLastTokenEndMs: 720)
    let sink = makeSink(recorder: recorder, telemetryState: state)
    sink.emit(.asrCompleted)
    #expect(
      recorder.breadcrumbs == [
        .init(
          stage: "asr", message: "ASR completed",
          dataKeys: [
            "asr_last_alignment_end_ms", "backend", "char_count", "duration_s", "language",
            "mode", "tail_dropped_ms",
          ])
      ])
  }

  @Test(".asrCompleted omits both tail keys when nil (streaming / Whisper, #950)")
  func asrCompletedOmitsTailKeysWhenNil() {
    let recorder = Recorder()
    let state = KernelTelemetryState()
    state.asrCompletedTelemetry = KernelASRCompletedTelemetry(
      durationSeconds: 0.3, charCount: 5, mode: "streaming", language: "en")
    let sink = makeSink(recorder: recorder, telemetryState: state)
    sink.emit(.asrCompleted)
    #expect(
      recorder.breadcrumbs == [
        .init(
          stage: "asr", message: "ASR completed",
          dataKeys: ["backend", "char_count", "duration_s", "language", "mode"])
      ])
  }

  @Test(".asrCompleted carries preserve + tuning keys when a tail was recovered (#950)")
  func asrCompletedCarriesPreserveKeys() {
    let recorder = Recorder()
    let state = KernelTelemetryState()
    state.asrCompletedTelemetry = KernelASRCompletedTelemetry(
      durationSeconds: 0.3, charCount: 5, mode: "batch", language: "en",
      droppedTailMs: 2_500, tailHadEnergy: true,
      usedTailPreservation: true, recoveredTailMs: 2_500, tailVoicedFraction: 0.92)
    let sink = makeSink(recorder: recorder, telemetryState: state)
    sink.emit(.asrCompleted)
    #expect(
      recorder.breadcrumbs == [
        .init(
          stage: "asr", message: "ASR completed",
          dataKeys: [
            "backend", "char_count", "duration_s", "language", "mode",
            "tail_dropped_ms", "tail_had_energy", "tail_preserved",
            "tail_preserved_ms", "tail_voiced_fraction",
          ])
      ])
  }

  @Test(".asrCompleted carries tail_refused_reason when eligible but not preserved (#950)")
  func asrCompletedCarriesRefusedReason() {
    let recorder = Recorder()
    let state = KernelTelemetryState()
    state.asrCompletedTelemetry = KernelASRCompletedTelemetry(
      durationSeconds: 0.3, charCount: 5, mode: "batch", language: "en",
      droppedTailMs: 1_000, tailHadEnergy: true,
      usedTailPreservation: false, tailVoicedFraction: 0.2,
      tailRefusedReason: "low_voiced_fraction")
    let sink = makeSink(recorder: recorder, telemetryState: state)
    sink.emit(.asrCompleted)
    #expect(
      recorder.breadcrumbs == [
        .init(
          stage: "asr", message: "ASR completed",
          dataKeys: [
            "backend", "char_count", "duration_s", "language", "mode",
            "tail_dropped_ms", "tail_had_energy", "tail_preserved",
            "tail_refused_reason", "tail_voiced_fraction",
          ])
      ])
  }

  @Test(".pipelineCompleted emits the TP:1032 breadcrumb")
  func pipelineCompletedEmission() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.pipelineCompleted)
    // Fixer item #3 restored OLD-TP:1032-1040's rich timing and paste-tier
    // payload, so production emits the full sorted key set again.
    #expect(
      recorder.breadcrumbs == [
        .init(
          stage: "pipeline", message: "Pipeline complete",
          dataKeys: ["asr_s", "backend", "e2e_s", "paste_tier", "polish_s"])
      ])
  }

  // MARK: - Heartpath 5b (#1520): dead-mic recovery forwarding

  @Test(".pipelineCompleted forwards a pending dead-mic recovery outcome")
  func pipelineCompletedForwardsDeadMicRecovery() {
    let recorder = Recorder()
    let captureTelemetry = CaptureTelemetryState()
    // Arm a watch as if an EARLIER session (5) retired a dead source; the sink's
    // FakeAudioCapture reports currentCaptureSessionID 0, a different (later)
    // session, so this completion resolves it.
    captureTelemetry.armDeadMicWatch(
      DeadMicRetireWatch(shape: "all_zero_from_start", transport: "bluetooth"), sessionID: 5)
    let sink = makeSink(recorder: recorder, captureTelemetry: captureTelemetry)

    sink.emit(.pipelineCompleted)

    #expect(recorder.deadMicRecoveries.count == 1)
    #expect(recorder.deadMicRecoveries.first?.recovered == true)
    #expect(recorder.deadMicRecoveries.first?.resolution == "later_success")
  }

  // MARK: - #4154 — a USB suffix completion resolves an earlier retire watch

  /// One simulator session drives two real takes: a whole-zero take that really
  /// retires (arming the watch through the kernel), then a confirmed-bound USB
  /// take ending in a zero suffix, which no longer retires. The sink shares the
  /// simulator's capture, telemetry state and watch store, as production does.
  private func priorRetireThenUSBSuffix() async throws -> (
    KernelRecordingSession, FakeAudioCapture
  ) {
    let clock = FakeClock()
    let capture = FakeAudioCapture()
    let vad = FakeVADSignalSource()
    let wrapper = KernelRecordingSession(
      engine: FakeEngine(behavior: .batchSuccess(text: "hello"), clock: clock),
      capture: capture, vad: vad, clock: clock, paste: FakePasteTarget(),
      minimumRecordingTicks: 0)
    capture.liveResolvedRoute = ResolvedRouteTransports(
      selected: "unknown", effective: "usb", routeReason: "system_default",
      routeFallbackReason: nil, inputSelectionMode: "auto", outputTransport: "display_port",
      routeResolutionSource: "helper_reported")

    // Take 1: whole-zero, eligible by default -> zero-signal terminal + retire.
    vad.evidence = .confirmedNoSpeech
    await wrapper.apply(.start)
    await wrapper.drainReadyWork()
    capture.deliverBuffer(frameCount: 32_000, amplitude: 0)
    await wrapper.drainReadyWork()
    await wrapper.apply(.stop)
    await wrapper.drainUntilConcluded()
    try #require(wrapper.testKernel.recordingOutcome == .failed(.zeroSignal))
    try #require(capture.retireCapturingSourceCallCount == 1, "precondition: take 1 retired")

    // Take 2: speech, then a qualifying zero suffix -> normal completion, no retire.
    vad.evidence = .voiced
    await wrapper.apply(.start)
    await wrapper.drainReadyWork()
    capture.deliverBuffer(frameCount: 24_000, amplitude: 0.2)
    capture.deliverBuffer(frameCount: 16_000, amplitude: 0)
    await wrapper.drainReadyWork()
    await wrapper.apply(.stop)
    await wrapper.drainUntilConcluded()
    try #require(wrapper.testKernel.recordingOutcome == .completed)
    try #require(capture.retireCapturingSourceCallCount == 1, "precondition: take 2 did not retire")
    try #require(wrapper.deadMicRecoveries.isEmpty, "the kernel did not resolve it as later_retire")
    return (wrapper, capture)
  }

  /// When this fails, the dead-mic recovery series misattributes a later durable
  /// completion: the earlier retire is never resolved, or is resolved twice. The
  /// resolution is mechanical; it does not establish that the mic recovered.
  @Test("#4154: a USB suffix completion resolves the earlier retire watch exactly once")
  func priorRetireThenUSBSuffixResolvesLaterSuccessExactlyOnce() async throws {
    let (wrapper, capture) = try await priorRetireThenUSBSuffix()
    let recorder = Recorder()
    let sink = makeSink(
      recorder: recorder, telemetryState: wrapper.telemetryState,
      captureTelemetry: wrapper.captureTelemetry, audioCapture: capture)

    sink.emit(.pipelineCompleted)
    sink.emit(.pipelineCompleted)

    #expect(recorder.deadMicRecoveries.count == 1)
    let outcome = try #require(recorder.deadMicRecoveries.first)
    #expect(outcome.recovered == true)
    #expect(outcome.resolution == "later_success")
    #expect(outcome.retireShape == "all_zero_from_start")
    #expect(outcome.retireTransport == "usb")
  }

  /// A degraded save is not a durable success: while the shared flag is set the
  /// sink leaves the earlier watch pending, and once it is cleared the sink's next
  /// completion resolves it exactly once. This does not run a later successful
  /// take. The flag's producer (`KernelFinalizationWiring`) is outside this
  /// simulator and is covered by `KernelFinalizationWiringTests`
  /// (`storeAbsorbsStorageFailure`, `storageFailureStillDeliversExactlyOnce`), so
  /// the test sets the flag the sink reads.
  @Test("#4154: a degraded save keeps the earlier watch pending until the flag clears")
  func historySaveFailureKeepsPriorWatchPending() async throws {
    let (wrapper, capture) = try await priorRetireThenUSBSuffix()
    let recorder = Recorder()
    let sink = makeSink(
      recorder: recorder, telemetryState: wrapper.telemetryState,
      captureTelemetry: wrapper.captureTelemetry, audioCapture: capture)

    wrapper.telemetryState.historySaveFailed = true
    sink.emit(.pipelineCompleted)
    #expect(recorder.deadMicRecoveries.isEmpty, "degraded save must not resolve")

    wrapper.telemetryState.historySaveFailed = false
    sink.emit(.pipelineCompleted)
    #expect(recorder.deadMicRecoveries.count == 1, "the watch was still pending")
    #expect(recorder.deadMicRecoveries.first?.resolution == "later_success")
  }

  @Test(".pipelineCompleted does NOT resolve a watch armed by the SAME session (#1520 P1)")
  func sameSessionCompletionDoesNotResolveDeadMicWatch() {
    let recorder = Recorder()
    let captureTelemetry = CaptureTelemetryState()
    // Arm with the SAME session id the sink's FakeAudioCapture reports (0) — the
    // becameZeroMidCapture take that armed at stop and now self-completes. It
    // must not fake its own recovery.
    captureTelemetry.armDeadMicWatch(
      DeadMicRetireWatch(shape: "became_zero_mid_capture", transport: "bluetooth"), sessionID: 0)
    let sink = makeSink(recorder: recorder, captureTelemetry: captureTelemetry)

    sink.emit(.pipelineCompleted)

    #expect(recorder.deadMicRecoveries.isEmpty)
  }

  @Test(".pipelineCompleted with a degraded save does NOT resolve the dead-mic watch")
  func degradedSaveDoesNotResolveDeadMicWatch() {
    let recorder = Recorder()
    let telemetryState = KernelTelemetryState()
    telemetryState.historySaveFailed = true  // degraded completion, no durable success
    let captureTelemetry = CaptureTelemetryState()
    captureTelemetry.armDeadMicWatch(
      DeadMicRetireWatch(shape: "all_zero_from_start", transport: "bluetooth"), sessionID: 5)
    let sink = makeSink(
      recorder: recorder, telemetryState: telemetryState, captureTelemetry: captureTelemetry)

    sink.emit(.pipelineCompleted)

    // A degraded save is not a durable success, so it must not be counted as a
    // recovery — the watch stays pending.
    #expect(recorder.deadMicRecoveries.isEmpty)
  }

  // #1174 A3 — matcher-set-adversarial: at the `.audioInterrupted` gate both
  // surviving causes are genuine unowned losses, so BOTH `.engineLost` and
  // `.deviceRemoved` capture `.audioCaptureFailed`. (#1543 removed the
  // XPC-connection cause, the only cause that used to be suppressed here;
  // `.maxDurationReached` was deleted by #1408 A3 — the cap routes as a normal
  // stop and can no longer reach this gate.) Every case resets recording state.

  @Test(".audioInterrupted(.engineLost) captures .audioCaptureFailed + resets state")
  func audioInterruptedEngineLostCaptures() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder, backend: .whisper)
    sink.emit(.audioInterrupted(cause: .engineLost))
    #expect(recorder.captureErrors.count == 1)
    #expect(recorder.captureErrors.first?.category == .audioCaptureFailed)
    #expect(recorder.captureErrors.first?.stage == "audio")
    #expect(
      recorder.captureErrors.first?.errorDescription.contains("Audio engine interrupted") == true)
    #expect(
      recorder.recordingStates == [
        .init(active: false, backend: nil, isStreaming: nil)
      ])
  }

  @Test("exactly the two unowned-loss causes capture at the .audioInterrupted terminal")
  func audioInterruptedExactlyTheUnownedLossesCapture() {
    // CaseIterable guard — if a future cause is added, this forces an explicit
    // capture/suppress decision rather than silently inheriting either branch.
    var capturingCauses: Set<EngineInterruptionCause> = []
    for cause in EngineInterruptionCause.allCases {
      let recorder = Recorder()
      let sink = makeSink(recorder: recorder)
      sink.emit(.audioInterrupted(cause: cause))
      if !recorder.captureErrors.isEmpty { capturingCauses.insert(cause) }
    }
    // #1408 split `.deviceRemoved` out of `.engineLost`. Both are recording-losing
    // interruptions with no other owner, so BOTH must still capture — otherwise
    // the split would silently halve the "audio capture failed" alert.
    #expect(capturingCauses == [.engineLost, .deviceRemoved])
  }

  // MARK: - #1408 the interruption counter (the salvage denominator)
  //
  // Suppressing `audio_capture_failed` on a salvaged dictation without a
  // replacement would mean we could count what device death COSTS but not how
  // often it HAPPENS. `audio.capture_interrupted` is that denominator: one emit
  // per interrupted session, at whatever terminal it reaches, salvaged or not.
  // It is deliberately not an error — a Bluetooth user walking away is not our
  // defect, and this must never page, email, or file a ticket.

  @Test("a salvaged completion emits the counter with salvage_succeeded, and NO capture error")
  func salvagedCompletionEmitsCounterNotError() {
    let recorder = Recorder()
    let telemetryState = KernelTelemetryState()
    telemetryState.interruptionCause = .engineLost
    let sink = makeSink(recorder: recorder, telemetryState: telemetryState)

    sink.emit(.pipelineCompleted)

    #expect(
      recorder.audioCaptureInterruptions == [
        .init(
          cause: "engine_lost", salvageAttempted: true, salvageSucceeded: true,
          // takeID nil: this suite's bare KernelTelemetryState has no session.
          terminalState: "completed", backend: "parakeet", takeID: nil)
      ])
    #expect(
      recorder.captureErrors.isEmpty,
      "a dictation the user successfully received must not raise a Sentry error")
  }

  @Test("an unsalvaged interruption emits BOTH the counter and the capture error")
  func unsalvagedInterruptionEmitsCounterAndError() {
    let recorder = Recorder()
    let telemetryState = KernelTelemetryState()
    telemetryState.interruptionCause = .engineLost
    let sink = makeSink(recorder: recorder, telemetryState: telemetryState)

    sink.emit(.audioInterrupted(cause: .engineLost))

    #expect(
      recorder.audioCaptureInterruptions == [
        .init(
          cause: "engine_lost", salvageAttempted: true, salvageSucceeded: false,
          terminalState: "audio_interrupted", backend: "parakeet", takeID: nil)
      ])
    #expect(recorder.captureErrors.count == 1, "the lost dictation is still a real loss")
  }

  // #1543: the former "unsalvageable cause reports salvage_attempted false"
  // test is gone with the XPC-connection cause — in-process every interruption
  // cause is recoverable, so there is no unsalvageable cause to exercise. The
  // `salvage_attempted == true` path is covered by
  // `salvagedCompletionEmitsCounterNotError` above.

  /// A session that was never interrupted must emit nothing. Otherwise the
  /// denominator counts every dictation and the salvage rate reads as ~100%.
  @Test("an ordinary completion emits no interruption counter")
  func ordinaryCompletionEmitsNoCounter() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)

    sink.emit(.pipelineCompleted)

    #expect(recorder.audioCaptureInterruptions.isEmpty)
  }

  /// One emit per interrupted session, whatever terminal it lands on. A per-arm
  /// emit would quietly miss the arm nobody thought of — a user cancelling
  /// mid-salvage, or salvaged audio that decodes to nothing.
  @Test("every terminal an interrupted session can reach emits exactly one counter")
  func everyInterruptedTerminalEmitsExactlyOnce() {
    let terminals: [(KernelLifecycleEvent, String)] = [
      (.pipelineCompleted, "completed"),
      (.audioInterrupted(cause: .engineLost), "audio_interrupted"),
      (.cancelled, "cancelled"),
      (.failed(.asrEmpty), "failed"),
      (.noSpeech(.vadGate), "no_speech"),
      (.discarded(.tooShort), "discarded"),
    ]
    for (event, expectedTerminal) in terminals {
      let recorder = Recorder()
      let telemetryState = KernelTelemetryState()
      telemetryState.interruptionCause = .engineLost
      let sink = makeSink(recorder: recorder, telemetryState: telemetryState)

      sink.emit(event)

      #expect(
        recorder.audioCaptureInterruptions.count == 1,
        "terminal \(expectedTerminal) must emit exactly one counter")
      #expect(recorder.audioCaptureInterruptions.first?.terminalState == expectedTerminal)
    }
  }

  /// Non-terminal events must not emit, even mid-interruption. Otherwise a single
  /// session inflates the counter once per lifecycle event it happens to fire.
  @Test("non-terminal events never emit the interruption counter")
  func nonTerminalEventsNeverEmitCounter() {
    let nonTerminals: [KernelLifecycleEvent] = [
      .pipelineStartingUp, .modelLoading, .recordingCommitted(isStreaming: false),
      .recordingStopped, .transcriptionStarted, .asrCompleted,
    ]
    for event in nonTerminals {
      let recorder = Recorder()
      let telemetryState = KernelTelemetryState()
      telemetryState.interruptionCause = .engineLost
      let sink = makeSink(recorder: recorder, telemetryState: telemetryState)

      sink.emit(event)

      #expect(recorder.audioCaptureInterruptions.isEmpty, "\(event) is not a terminal")
    }
  }

  @Test(".asrFailed carries the coreml.* keys for a raw CoreML error and none otherwise (#3027)")
  func asrFailedCarriesCoreMLKeys() {
    let coreML = KernelTelemetryState()
    coreML.transcriptionFailureError = NSError(
      domain: "com.apple.CoreML", code: 0,
      userInfo: [NSLocalizedDescriptionKey: "Error computing NN outputs."])
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder, telemetryState: coreML)
    sink.emit(.failed(.asrFailed))
    #expect(recorder.captureErrors.count == 1)
    #expect(recorder.captureErrors.first?.category == .asrFailed)
    #expect(recorder.captureErrors.first?.extraKeys.contains("coreml.code") == true)
    #expect(recorder.captureErrors.first?.extraKeys.contains("coreml.description") == true)

    let other = KernelTelemetryState()
    other.transcriptionFailureError = NSError(domain: NSPOSIXErrorDomain, code: 5, userInfo: nil)
    let recorder2 = Recorder()
    let sink2 = makeSink(recorder: recorder2, telemetryState: other)
    sink2.emit(.failed(.asrFailed))
    #expect(recorder2.captureErrors.count == 1)
    #expect(recorder2.captureErrors.first?.extraKeys.contains("coreml.code") == false)
  }

  @Test(".asrInterrupted(wasRecording: true) emits captureError + state(false)")
  func asrInterruptedEmissionFromRecording() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder, backend: .whisper)
    sink.emit(.asrInterrupted(wasRecording: true))
    #expect(recorder.captureErrors.count == 1)
    #expect(recorder.captureErrors.first?.category == .xpcServiceError)
    #expect(recorder.captureErrors.first?.stage == "asr")
    // PR-5 Rung 5 Pass 2 #3 — the crash message names the backend again
    // (parity with OLD `WhisperKitPipeline.swift:1217`).
    #expect(
      recorder.captureErrors.first?.errorDescription == "ASR XPC service crashed (Whisper)")
    #expect(
      recorder.recordingStates == [
        .init(active: false, backend: nil, isStreaming: nil)
      ])
  }

  @Test(".asrInterrupted(wasRecording: false) threads the flag (matrix #3)")
  func asrInterruptedEmissionFromTranscribing() {
    // Old TP:1145 reported `was_recording == state == .recording` at crash
    // time. The earlier draft hardcoded `true` and would have
    // misclassified mid-transcribe XPC crashes as crashed-while-recording.
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.asrInterrupted(wasRecording: false))
    #expect(recorder.captureErrors.count == 1)
    #expect(recorder.captureErrors.first?.category == .xpcServiceError)
    // No salvage attempt was recorded on this bare telemetryState — the
    // signal must stay absent, not a false-positive key (#1707).
    #expect(!(recorder.captureErrors.first?.extraKeys.contains("asr_salvage_outcome") ?? true))
  }

  @Test(".asrInterrupted threads asr_salvage_outcome when a salvage was attempted (#1707)")
  func asrInterruptedThreadsSalvageOutcome() {
    let telemetryState = KernelTelemetryState()
    telemetryState.interruptedSalvageSource = .asr
    telemetryState.asrSalvageOutcome = .rewarmFailed
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder, telemetryState: telemetryState)
    sink.emit(.asrInterrupted(wasRecording: true))
    #expect(recorder.captureErrors.count == 1)
    #expect(recorder.captureErrors.first?.extraKeys.contains("asr_salvage_outcome") == true)
  }

  @Test(
    "#1707 Phase 2: .asrInterrupted surfaces asr_retry_outcome when a preempting interruption left a retry at .attempted"
  )
  func asrInterruptedThreadsRetryOutcome() {
    let telemetryState = KernelTelemetryState()
    telemetryState.asrRetryOutcome = .attempted
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder, telemetryState: telemetryState)
    sink.emit(.asrInterrupted(wasRecording: true))
    #expect(recorder.captureErrors.count == 1)
    #expect(recorder.captureErrors.first?.extraKeys.contains("asr_retry_outcome") == true)
  }

  @Test(
    "#1707 Phase 2: .asrInterrupted omits asr_retry_outcome when no Phase-2 retry was ever consulted"
  )
  func asrInterruptedOmitsRetryOutcomeWhenNil() {
    let telemetryState = KernelTelemetryState()
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder, telemetryState: telemetryState)
    sink.emit(.asrInterrupted(wasRecording: true))
    #expect(recorder.captureErrors.count == 1)
    #expect(recorder.captureErrors.first?.extraKeys.contains("asr_retry_outcome") == false)
  }

  @Test(".discarded carries the reason as a data field (PR-1 §B.7.4)")
  func discardedEmission() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.discarded(.tooShort))
    #expect(
      recorder.breadcrumbs == [
        .init(stage: "recording", message: "Recording discarded", dataKeys: ["reason"])
      ])
  }

  @Test(".noSpeech(.vadGate) emits the TP:787 breadcrumb (r7)")
  func noSpeechVADGateEmission() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.noSpeech(.vadGate))
    // Round 2 item #15 restored OLD-TP:787-804's `mode`, `peak_audio_level`,
    // `raw_sample_count` fields.
    //
    // #1845 CHANGED THIS EXPECTATION DELIBERATELY: with no `noSpeechTelemetry`
    // stamped, `peak_audio_level` is now ABSENT rather than `0`. It used to be
    // defaulted, which meant a take with no measurement was reported as having
    // measured exact zero — the signature of a digitally dead channel. This
    // assertion is the regression test for that removal: if the default ever
    // returns, `peak_audio_level` reappears here and this fails.
    #expect(
      recorder.breadcrumbs == [
        .init(
          stage: "asr", message: "VAD gate: no speech detected, skipping ASR",
          dataKeys: ["backend", "mode", "raw_sample_count"])
      ])
  }

  // MARK: - #1845 `audio.vad_gate_no_speech`

  /// The sink must emit the tally alongside the breadcrumb, carrying every value
  /// the classifier and the frozen take state supplied.
  @Test("#1845: .vadGate emits the tally with the frozen measurement and route")
  func vadGateNoSpeechEmitsTally() {
    let recorder = Recorder()
    let state = KernelTelemetryState()
    state.takeID = "take-1845"
    state.noSpeechTelemetry = KernelNoSpeechTelemetry(
      mode: "batch",
      rawSampleCount: 16_000,
      peakAudioLevel: 0.0007,
      wholeBufferRMS: 0.0004,
      maxWindowRMS: 0.0009,
      effectiveTransport: "built_in",
      selectedTransport: "unknown",
      inputSelectionMode: "auto",
      inputDeviceKind: "jack_input"
    )
    let sink = makeSink(recorder: recorder, telemetryState: state)

    sink.emit(.noSpeech(.vadGate))

    #expect(recorder.vadGateNoSpeechCalls.count == 1)
    let call = try! #require(recorder.vadGateNoSpeechCalls.first)
    #expect(call.mode == "batch")
    #expect(call.rawSampleCount == 16_000)
    #expect(call.peakAudioLevel == 0.0007)
    #expect(call.wholeBufferRMS == 0.0004)
    #expect(call.maxWindowRMS == 0.0009)
    #expect(call.effectiveTransport == "built_in")
    #expect(call.selectedTransport == "unknown")
    #expect(call.inputSelectionMode == "auto")
    // #1845: the field that makes a jack-connected microphone distinguishable
    // from the internal one. Both report transport `built_in`, so without this
    // the two are the same row — and the jack case is the population the issue
    // exists to measure.
    #expect(call.inputDeviceKind == "jack_input")
    // The take key must survive to the tally. The generic terminal postamble
    // clears it, and only its placement AFTER the event-specific arm saves this.
    // If that postamble is ever hoisted above the switch, this assertion fails
    // rather than the property silently emptying.
    #expect(call.takeID == "take-1845")
    // #3834: `.vadGate` is the source the kernel selects ONLY above the
    // advisory bar, so its row says the advisory was eligible.
    #expect(call.advisoryEligible == true)
  }

  /// #3834: dead air below the advisory bar ends silently but must still be
  /// COUNTED, with the same frozen facts, so `audio.vad_gate_no_speech` keeps
  /// its population (every dead-air exit) and the eligible share is readable.
  /// Fails if the silent source drops out of the tally or reports eligibility.
  @Test("#3834: .vadGateSilent emits the same tally with advisory_eligible false")
  func vadGateSilentEmitsTallyNotEligible() {
    let recorder = Recorder()
    let state = KernelTelemetryState()
    state.takeID = "take-3834"
    state.noSpeechTelemetry = KernelNoSpeechTelemetry(
      mode: "batch",
      rawSampleCount: 12_000,
      peakAudioLevel: 0.0042,
      wholeBufferRMS: 0.0006,
      maxWindowRMS: 0.0015,
      effectiveTransport: "usb",
      selectedTransport: "usb",
      inputSelectionMode: "explicit",
      inputDeviceKind: nil
    )
    let sink = makeSink(recorder: recorder, telemetryState: state)

    sink.emit(.noSpeech(.vadGateSilent))

    #expect(recorder.vadGateNoSpeechCalls.count == 1)
    let call = try! #require(recorder.vadGateNoSpeechCalls.first)
    #expect(call.advisoryEligible == false)
    #expect(call.mode == "batch")
    #expect(call.rawSampleCount == 12_000)
    #expect(call.peakAudioLevel == 0.0042)
    #expect(call.wholeBufferRMS == 0.0006)
    #expect(call.maxWindowRMS == 0.0015)
    #expect(call.effectiveTransport == "usb")
    #expect(call.inputDeviceKind == nil, "omit-when-nil must survive the silent source")
    #expect(call.takeID == "take-3834")
    // Same breadcrumb as `.vadGate`: ASR was skipped on this source too.
    #expect(
      recorder.breadcrumbs.contains {
        $0.message == "VAD gate: no speech detected, skipping ASR"
      })
  }

  /// A missing measurement must arrive as `nil`, never as `0`. This is the
  /// event's core correctness property: an exact zero is a real and highly
  /// meaningful hardware observation, so absent data must not impersonate it.
  @Test("#1845: an unmeasured take reports nil energy values, never zero")
  func vadGateNoSpeechReportsNilNotZero() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)

    sink.emit(.noSpeech(.vadGate))

    let call = try! #require(recorder.vadGateNoSpeechCalls.first)
    #expect(call.peakAudioLevel == nil, "a missing reading must not be emitted as exact zero")
    #expect(call.wholeBufferRMS == nil)
    #expect(call.maxWindowRMS == nil)
    #expect(call.effectiveTransport == nil)
  }

  /// Exhaustive negative control. Every OTHER lifecycle event must leave the
  /// tally untouched — a per-terminal spot check would miss whichever arm nobody
  /// thought of, which is the failure mode `classify-by-producer-not-by-name`
  /// exists to prevent.
  @Test(
    "#1845: no other lifecycle event emits the tally",
    arguments: [
      KernelLifecycleEvent.noSpeech(.asrEmptyNoSpeech),
      .noSpeech(.emptyAfterProcessing),
      .pipelineStartingUp,
      .recordingCommitted(isStreaming: false),
      .recordingStopped,
      .transcriptionStarted,
      .discarded(.tooShort),
      .cancelled,
      .pipelineCompleted,
    ] as [KernelLifecycleEvent]
  )
  func vadGateNoSpeechDoesNotFireOnOtherEvents(event: KernelLifecycleEvent) {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)

    sink.emit(event)

    #expect(
      recorder.vadGateNoSpeechCalls.isEmpty,
      "\(event) must not emit audio.vad_gate_no_speech")
  }

  /// The sink must not re-derive the route from LIVE capture state. The fake
  /// reports its own live route; the frozen take route says something different;
  /// the frozen one must win. This fails if the sink is ever changed to read
  /// `audioCapture.currentResolvedRoute`.
  @Test("#1845: the tally uses the frozen take route, not live capture state")
  func vadGateNoSpeechPrefersFrozenRoute() {
    let recorder = Recorder()
    let state = KernelTelemetryState()
    state.noSpeechTelemetry = KernelNoSpeechTelemetry(
      mode: "batch",
      rawSampleCount: 16_000,
      peakAudioLevel: 0.0007,
      effectiveTransport: "usb",
      selectedTransport: "usb",
      inputSelectionMode: "explicit"
    )
    let capture = FakeAudioCapture()
    capture.liveResolvedRoute = ResolvedRouteTransports(
      selected: "bluetooth", effective: "bluetooth", routeReason: "test",
      routeFallbackReason: nil, inputSelectionMode: "auto", outputTransport: "unknown",
      routeResolutionSource: "app_derived")
    let sink = KernelLifecycleTelemetrySink(
      backend: .parakeet,
      audioCapture: capture,
      context: KernelSessionContext(),
      captureTelemetry: CaptureTelemetryState(),
      telemetryState: state,
      breadcrumb: { _, _, _ in },
      updateTakeID: { _ in },
      vadGateNoSpeech: {
        backend, mode, rawSampleCount, peak, wholeRMS, maxWindowRMS, durationMs,
        effectiveTransport, selectedTransport, inputSelectionMode, deviceKind, nativeRate,
        nativeChannels, inputChannel, takeID, advisoryEligible in
        recorder.vadGateNoSpeechCalls.append(
          Recorder.VADGateNoSpeechCall(
            backend: backend, mode: mode, rawSampleCount: rawSampleCount,
            peakAudioLevel: peak, wholeBufferRMS: wholeRMS, maxWindowRMS: maxWindowRMS,
            durationMs: durationMs, effectiveTransport: effectiveTransport,
            selectedTransport: selectedTransport, inputSelectionMode: inputSelectionMode,
            inputDeviceKind: deviceKind,
            captureNativeRateHz: nativeRate, captureNativeChannelCount: nativeChannels,
            captureInputChannel: inputChannel,
            takeID: takeID, advisoryEligible: advisoryEligible))
      })

    sink.emit(.noSpeech(.vadGate))

    let call = try! #require(recorder.vadGateNoSpeechCalls.first)
    #expect(call.effectiveTransport == "usb", "live capture route leaked into the tally")
    #expect(call.selectedTransport == "usb")
    #expect(call.inputSelectionMode == "explicit")
  }

  @Test(".noSpeech(.asrEmptyNoSpeech) emits the TP:902 breadcrumb (r7)")
  func noSpeechASREmptyEmission() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.noSpeech(.asrEmptyNoSpeech))
    // Round 2 enrichment added `mode` to this breadcrumb alongside the
    // existing `backend` field.
    #expect(
      recorder.breadcrumbs == [
        .init(
          stage: "asr", message: "ASR empty (no speech detected)",
          dataKeys: ["backend", "mode"])
      ])
  }

  @Test(
    ".noSpeech(.emptyAfterProcessing) emits the #1358 processing breadcrumb, NOT a heart-path capture",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1358",
      "filler-only capture must end quietly, no Sentry error"
    ))
  func noSpeechEmptyAfterProcessingEmission() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.noSpeech(.emptyAfterProcessing))
    // Breadcrumb only — mirrors the #979 asr-empty downgrade. The old bug fired
    // a `heart_path_finalization` `emitCaptureError`; this must NOT.
    #expect(
      recorder.breadcrumbs == [
        .init(
          stage: "processing", message: "Text processing produced no lexical content",
          dataKeys: ["backend"])
      ])
    #expect(
      recorder.captureErrors.isEmpty,
      "no heart_path_finalization Sentry capture for a quiet no-speech outcome")
  }

  /// #1846 CHANGED THE `recordingStates` HALF OF THIS TEST, deliberately.
  ///
  /// The invariant this test protects is the §B.7.4 only-one-new-event rule: a
  /// cancel must not produce a breadcrumb, a Sentry error, or a PostHog event.
  /// That half is untouched. `updateRecordingState` is neither — it is an
  /// idempotent write to the `recording.active` SCOPE TAG, and asserting it was
  /// empty was asserting the #1846 defect: a cancelled take left
  /// `recording.active=true` on the scope, so the next unrelated Sentry event in
  /// that process inherited it and read as "crashed while recording".
  ///
  /// The oracle was not fitted to the change. The defect is proved independently
  /// by `KernelLifecycleRecordingScopeBaselineTests`, which is RED on unmodified
  /// `origin/main` for exactly this reason.
  @Test(".cancelled emits no event, and now clears recording scope (#1846)")
  func cancelledEmitsNothing() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.cancelled)
    #expect(recorder.breadcrumbs.isEmpty)
    #expect(recorder.captureErrors.isEmpty)
    #expect(recorder.audioRoutes.isEmpty)
    #expect(recorder.dictationsInvoked.isEmpty)
    // The generic terminal postamble, and only it — exactly one inactive write.
    #expect(
      recorder.recordingStates == [
        Recorder.RecordingStateCall(active: false, backend: nil, isStreaming: nil)
      ])
  }

  // MARK: - Per-failure-reason coverage (10 positive + 2 r8 negative)

  @Test(".failed(.modelWedged) emits .modelLoadWedged captureError + telemetry")
  func failedModelWedgedEmission() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.failed(.modelWedged))
    #expect(recorder.captureErrors.count == 1)
    #expect(recorder.captureErrors.first?.category == .modelLoadWedged)
    #expect(recorder.captureErrors.first?.stage == "asr")
    #expect(recorder.modelLoadWedgedBackends == ["parakeet"])
  }

  @Test(".failed(.modelLoadFailed) emits .modelLoadFailed captureError")
  func failedModelLoadFailedEmission() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.failed(.modelLoadFailed))
    #expect(recorder.captureErrors.count == 1)
    #expect(recorder.captureErrors.first?.category == .modelLoadFailed)
    #expect(recorder.captureErrors.first?.stage == "asr")
  }

  /// #1525 PR J-1: `modelLoadError` narrowed to `(any Error & StableSentryErrorIdentity)?`
  /// — a bare `NSError` no longer type-checks here. This fixture preserves the test's
  /// intent (assert the real thrown error's message reaches the captured event, not a
  /// synthesized placeholder) while conforming.
  private struct FixtureModelLoadError: Error, LocalizedError, StableSentryErrorIdentity {
    let sentryFingerprintDescriptor = "WhisperKit#42"
    let sentrySemanticID = "test.fixture_model_load_error"
    var errorDescription: String? { "CoreML model failed to compile" }
  }

  @Test(".failed(.modelLoadFailed) surfaces the real thrown error (Pass 2 #2)")
  func failedModelLoadFailedUsesRealError() {
    let recorder = Recorder()
    let state = KernelTelemetryState()
    state.modelLoadError = FixtureModelLoadError()
    let sink = makeSink(recorder: recorder, telemetryState: state)
    sink.emit(.failed(.modelLoadFailed))
    #expect(recorder.captureErrors.count == 1)
    // PR-5 Rung 5 Pass 2 #2 — the captured error is the real thrown one,
    // NOT a synthesized "Model load failed" placeholder (parity with OLD
    // `WhisperKitPipeline.swift:475-477`).
    #expect(
      recorder.captureErrors.first?.errorDescription == "CoreML model failed to compile")
  }

  /// #1658 PR J-2: pins the defensive nil-property fallback identity. Both current
  /// production adapters enforce ready-or-throw, so a nil `modelLoadError` at
  /// `.loadFailed` is not a demonstrated production path — but the sink's fallback
  /// must keep its shipped identity if one ever reaches it.
  @Test(".failed(.modelLoadFailed) with modelLoadError nil emits the fixed fallback identity")
  func failedModelLoadFailedNilPropertyUsesFallbackIdentity() {
    var capturedIdentity: String?
    var capturedDescriptor: String?
    var captureCount = 0
    let sink = KernelLifecycleTelemetrySink(
      backend: .parakeet,
      audioCapture: FakeAudioCapture(),
      context: KernelSessionContext(),
      captureTelemetry: CaptureTelemetryState(),
      telemetryState: KernelTelemetryState(),
      // #1846: injected inert so the terminal postamble cannot reach the real
      // Sentry scope from a direct construction.
      updateRecordingState: { _, _, _ in },
      updateTakeID: { _ in },
      captureError: { error, _, _, _ in
        captureCount += 1
        capturedIdentity = error.sentrySemanticID
        capturedDescriptor = error.sentryFingerprintDescriptor
      })
    sink.emit(.failed(.modelLoadFailed))
    #expect(captureCount == 1)
    #expect(capturedDescriptor == "EnviousWispr#-10")
    #expect(capturedIdentity == "kernel.model_load_failed")
  }

  @Test(".failed(.captureStartFailed) emits .audioCaptureFailed captureError")
  func failedCaptureStartFailedEmission() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.failed(.captureStartFailed))
    #expect(recorder.captureErrors.count == 1)
    #expect(recorder.captureErrors.first?.category == .audioCaptureFailed)
    #expect(recorder.captureErrors.first?.stage == "recording")
  }

  @Test(
    ".failed(.noMicrophoneFound) downgrades to a breadcrumb, emits NO captureError (#2968)",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/2968", "no-microphone Sentry noise"))
  func failedNoMicrophoneFoundEmission() throws {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.failed(.noMicrophoneFound))
    // #2968: no input device is the user's hardware, not our defect (the
    // #1558 held-release watch that kept it alerting closed 2026-07-15).
    #expect(recorder.captureErrors.isEmpty)
    let crumb = try #require(recorder.breadcrumbs.first)
    #expect(crumb.stage == "recording")
    #expect(crumb.message == "No microphone found")
    #expect(
      recorder.breadcrumbData.first?["capture.failure_mode"] as? String == "no_microphone_found")
  }

  @Test(
    ".failed(.asrEmpty) downgrades to a breadcrumb, emits NO captureError (#979)",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/979", "ASR-empty non-bug"))
  func failedASREmptyDowngradedToBreadcrumb() throws {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.failed(.asrEmpty))
    // #979: ASR-empty on non-speech is an expected outcome, not an error — no
    // Sentry error means no auto-filed issue. A context-only breadcrumb instead.
    #expect(recorder.captureErrors.isEmpty)
    let crumb = try #require(recorder.breadcrumbs.first { $0.stage == "asr" })
    #expect(crumb.message == "ASR returned empty text despite speech evidence")
  }

  // Adversarial control: the downgrade is scoped to `.asrEmpty` ONLY — sibling
  // failure terminals still emit a real Sentry error (see
  // failedModelLoadFailedEmission / failedCaptureStartFailedEmission above).
  @Test(".failed(.asrEmpty) downgrade does NOT silence sibling failure terminals")
  func asrEmptyDowngradeIsScoped() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.failed(.captureStartFailed))
    #expect(recorder.captureErrors.count == 1)
    #expect(recorder.captureErrors.first?.category == .audioCaptureFailed)
  }

  @Test(".failed(.emptyAfterProcessing) emits .heartPathFinalization captureError")
  func failedEmptyAfterProcessingEmission() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.failed(.emptyAfterProcessing))
    #expect(recorder.captureErrors.count == 1)
    #expect(recorder.captureErrors.first?.category == .heartPathFinalization)
    #expect(recorder.captureErrors.first?.stage == "processing")
  }

  // #1167: a clean completion stamps the "transcript durably saved" success
  // marker; a degraded-save completion (history write threw, delivery still
  // ran) must NOT — the marker gates on `telemetryState.historySaveFailed`.
  @Test(".pipelineCompleted records the success marker when the save succeeded")
  func pipelineCompletedRecordsSuccessMarkerOnSave() {
    let recorder = Recorder()
    let captureTelemetry = CaptureTelemetryState()
    let state = KernelTelemetryState()
    state.historySaveFailed = false
    let sink = makeSink(
      recorder: recorder, telemetryState: state, captureTelemetry: captureTelemetry)
    sink.emit(.pipelineCompleted)
    #expect(captureTelemetry.timeSinceLastSuccessfulRecordingMs() != nil)
  }

  @Test(".pipelineCompleted withholds the success marker on a degraded save (#1167)")
  func pipelineCompletedWithholdsSuccessMarkerOnSaveFailure() {
    let recorder = Recorder()
    let captureTelemetry = CaptureTelemetryState()
    let state = KernelTelemetryState()
    state.historySaveFailed = true
    let sink = makeSink(
      recorder: recorder, telemetryState: state, captureTelemetry: captureTelemetry)
    sink.emit(.pipelineCompleted)
    #expect(captureTelemetry.timeSinceLastSuccessfulRecordingMs() == nil)
  }

  @Test(".failed(.asrFailed) emits .asrFailed captureError at 'transcription'")
  func failedASRFailedEmission() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.failed(.asrFailed))
    #expect(recorder.captureErrors.count == 1)
    #expect(recorder.captureErrors.first?.category == .asrFailed)
    #expect(recorder.captureErrors.first?.stage == "transcription")
  }

  @Test(
    "#1707 Phase 2: .failed(.asrFailed) surfaces asr_retry_outcome when this session exhausted its retry"
  )
  func failedASRFailedThreadsRetryOutcome() {
    let telemetryState = KernelTelemetryState()
    telemetryState.asrRetryOutcome = .retryExhausted
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder, telemetryState: telemetryState)
    sink.emit(.failed(.asrFailed))
    #expect(recorder.captureErrors.count == 1)
    #expect(recorder.captureErrors.first?.extraKeys.contains("asr_retry_outcome") == true)
  }

  @Test(
    "#1707 Phase 2: .failed(.asrFailed) omits asr_retry_outcome for a pre-capture failure (retry never consulted)"
  )
  func failedASRFailedOmitsRetryOutcomeWhenNil() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.failed(.asrFailed))
    #expect(recorder.captureErrors.count == 1)
    #expect(recorder.captureErrors.first?.extraKeys.contains("asr_retry_outcome") == false)
  }

  @Test(".failed(.asrWedged) routes through the same .asrFailed/transcription path")
  func failedASRWedgedEmission() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.failed(.asrWedged))
    #expect(recorder.captureErrors.count == 1)
    #expect(recorder.captureErrors.first?.category == .asrFailed)
    #expect(recorder.captureErrors.first?.stage == "transcription")
  }

  /// Row 8 (#1525 PR J-1): `transcriptionFailureError` stays `(any Error)?` because
  /// Parakeet's raw-vendor passthrough can be a non-conforming, non-CoreML error too.
  /// A miss must still fire exactly one event under the fixed `.unexpectedTranscriptionFailure`
  /// identity — never silently drop the alert.
  @Test(
    ".failed(.asrFailed) with a non-CoreML raw transcription error normalizes to .unexpectedTranscriptionFailure"
  )
  func failedASRFailedNonCoreMLNormalizesToUnexpected() {
    struct OpaqueTranscriptionError: Error {}
    var capturedIdentity: String?
    var captureCount = 0
    let state = KernelTelemetryState()
    state.transcriptionFailureError = OpaqueTranscriptionError()
    let sink = KernelLifecycleTelemetrySink(
      backend: .parakeet,
      audioCapture: FakeAudioCapture(),
      context: KernelSessionContext(),
      captureTelemetry: CaptureTelemetryState(),
      telemetryState: state,
      // #1846: injected inert so the terminal postamble cannot reach the real
      // Sentry scope from a direct construction.
      updateRecordingState: { _, _, _ in },
      updateTakeID: { _ in },
      captureError: { error, _, _, _ in
        captureCount += 1
        capturedIdentity = error.sentrySemanticID
      })
    sink.emit(.failed(.asrFailed))
    #expect(captureCount == 1)
    #expect(capturedIdentity == "boundary.unexpected_transcription_failure")
  }

  @Test(
    ".failed(.permissionDenied) downgrades to a breadcrumb, emits NO captureError (#2550)",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/2550", "permission-denied Sentry noise"))
  func failedPermissionDeniedEmission() throws {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.failed(.permissionDenied))
    // #2550: a denied microphone is a user/OS permission state, not our
    // defect — no alerting Sentry error, only a non-alerting breadcrumb.
    #expect(recorder.captureErrors.isEmpty)
    let crumb = try #require(recorder.breadcrumbs.first)
    #expect(crumb.stage == "recording")
    #expect(crumb.message == "Microphone permission denied")
    #expect(
      recorder.breadcrumbData.first?["capture.failure_mode"] as? String == "permission_denied")
  }

  @Test(".failed(.prepareFailed) emits .audioCaptureFailed captureError")
  func failedPrepareFailedEmission() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.failed(.prepareFailed))
    #expect(recorder.captureErrors.count == 1)
    #expect(recorder.captureErrors.first?.category == .audioCaptureFailed)
    #expect(recorder.captureErrors.first?.stage == "recording")
  }

  // MARK: - r8 NEGATIVE tests (skip-not-share)
  //
  // The rich `HeartPathTelemetryEmitter` owns these two terminals
  // (`stallFired(ctx:)` / `noAudioCaptured(ctx:)`). The lifecycle sink MUST
  // NOT emit a duplicate `captureError(.audioCaptureFailed)` for them —
  // otherwise PR-4b.4 cutover doubles Sentry counts for every stall and every
  // no-audio incident. The observer still routes the lifecycle event INTO
  // the sink (proved by `KernelHeartPathTelemetryObserverTests`); the sink
  // intentionally produces zero side-effect.

  /// #1846 CHANGED THE `recordingStates` HALF OF THIS TEST, deliberately, and the
  /// r8 invariant it exists for is intact.
  ///
  /// r8 is about DUPLICATION: `HeartPathTelemetryEmitter` owns the rich Sentry
  /// emission for this terminal, so a second `captureError` here would double
  /// every stall's Sentry count. That still holds. It does NOT extend to the
  /// recording-scope clear, because the rich emitter never wrote that tag. Before
  /// #1846, the four production clear sites were this sink's two interruption
  /// arms, its `.recordingStopped` marker, and `KernelDictationDriver`'s direct
  /// engine-interruption write. A stall therefore left `recording.active=true` on
  /// the scope with nothing to clear it, which is the defect, not the contract.
  @Test(".failed(.captureStalled) emits no duplicate, and now clears recording scope (#1846)")
  func failedCaptureStalledEmitsNothing() {
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.failed(.captureStalled))
    #expect(recorder.captureErrors.isEmpty)
    #expect(recorder.breadcrumbs.isEmpty)
    #expect(recorder.audioRoutes.isEmpty)
    #expect(recorder.dictationsInvoked.isEmpty)
    #expect(recorder.modelLoadWedgedBackends.isEmpty)
    #expect(
      recorder.recordingStates == [
        Recorder.RecordingStateCall(active: false, backend: nil, isStreaming: nil)
      ])
  }

  @Test(
    ".failed(.noAudioCaptured) DOES emit captureError — no other path wires it (Codex review #11 r3)"
  )
  func failedNoAudioCapturedEmitsCaptureError() {
    // The earlier r8 patch tried to skip this case symmetrically with
    // `.captureStalled`, but grep verified asymmetry: the rich
    // `HeartPathTelemetryEmitter.noAudioCaptured(ctx:)` is called ONLY from
    // Parakeet pipeline / KernelDictationDriver — both bypassed by the
    // kernel-driver cutover. The lifecycle sink IS the only no-audio
    // emitter in the new factory stack; skipping here would drop the
    // signal entirely.
    let recorder = Recorder()
    let sink = makeSink(recorder: recorder)
    sink.emit(.failed(.noAudioCaptured))
    #expect(recorder.captureErrors.count == 1)
    #expect(recorder.captureErrors.first?.category == .audioCaptureFailed)
    #expect(recorder.captureErrors.first?.stage == "recording")
  }

  @Test(
    ".failed(.noAudioCaptured) routes through the rich sink when wired (Div 6)"
  )
  func failedNoAudioCapturedRoutesRichSinkWhenWired() {
    // Div 6 of seam audit (TP:273-291): when the factory wires
    // `noAudioCapturedRich` to the emitter, the sink builds the full
    // NoAudioContext and dispatches there instead of falling back to
    // the basic captureError. The captureError recorder must stay
    // empty in this path (the rich sink owns the dedup contract +
    // Sentry emission).
    let recorder = Recorder()
    var richCalls: [NoAudioContext] = []
    let sink = KernelLifecycleTelemetrySink(
      backend: .parakeet,
      audioCapture: FakeAudioCapture(),
      context: KernelSessionContext(),
      captureTelemetry: CaptureTelemetryState(),
      // #1846: injected inert so the terminal postamble cannot reach the real
      // Sentry scope from a direct construction.
      updateRecordingState: { _, _, _ in },
      updateTakeID: { _ in },
      captureError: { error, category, stage, extra in
        recorder.captureErrors.append(
          Recorder.CaptureErrorCall(
            category: category, stage: stage, errorDescription: error.localizedDescription,
            extraKeys: (extra?.keys.map { $0 } ?? []).sorted()))
      },
      noAudioCapturedRich: { ctx in richCalls.append(ctx) })
    sink.emit(.failed(.noAudioCaptured))
    #expect(recorder.captureErrors.isEmpty)
    #expect(richCalls.count == 1)
    // The ctx must carry the rich payload that the basic-error path lost.
    #expect(richCalls.first?.route == "fake")
    #expect(richCalls.first?.captureSourceType != "")
  }

  // MARK: - Backend-parametrization regression (r6)

  @Test("sink emits backend.rawValue, not a hardcoded 'parakeet' string")
  func backendParametrizationIsRespected() {
    let recorder = Recorder()
    let context = KernelSessionContext()
    context.config = .testDefault()
    let sink = makeSink(recorder: recorder, backend: .whisper, context: context)
    sink.emit(.recordingCommitted(isStreaming: false))
    // updateRecordingState argument must come from the injected backend, not
    // a hardcoded literal.
    #expect(recorder.recordingStates.first?.backend == "whisper")
  }

  // MARK: - Per-dictation take key (#1846)

  /// Two fixed, distinct ids. Literal rather than `UUID()` so a failure message
  /// names a stable value and the assertions cannot pass by comparing a freshly
  /// generated id to itself.
  private static let takeA = "9f2c1d84-6b3a-4e07-9c51-0a7d2e6f1b33"
  private static let takeB = "1e5b7a90-2c46-4d18-8f03-6b9e4a2c7d51"

  /// Every `KernelLifecycleEvent` the sink can receive, with one representative
  /// payload per case.
  ///
  /// MAINTENANCE: `isTerminalMirror` below is an exhaustive switch, so adding a
  /// case to `KernelLifecycleEvent` breaks THIS FILE at compile time. When that
  /// happens, add the new case to this list as well and bump the two count
  /// assertions in `everyTerminalClearsTheTakeKeyExactlyOnce`. The count
  /// assertions exist so the bump is a deliberate edit rather than a silent
  /// omission — a new terminal that nobody added here would otherwise be
  /// untested while the suite stayed green.
  private static let allEvents: [KernelLifecycleEvent] = [
    // Non-terminal.
    .pipelineStartingUp,
    .modelLoading,
    .recordingCommitted(isStreaming: false),
    .recordingStopped,
    .transcriptionStarted,
    .asrCompleted,
    // Terminal — the eight `terminalStateLabel` recognises (#1920 added the
    // eighth).
    .pipelineCompleted,
    .failed(.asrEmpty),
    .audioInterrupted(cause: .engineLost),
    .asrInterrupted(wasRecording: true),
    .discarded(.tooShort),
    .noSpeech(.vadGate),
    .cancelled,
    .asrEmptyDespiteAudio,
  ]

  /// A deliberate COMPILE-TIME MIRROR of the production `terminalStateLabel`
  /// switch. Duplicating a production switch is normally the defect, not the
  /// test — the justification here is that the duplicate is the detector: it is
  /// exhaustive, so it cannot compile once a case is added, which is what drags
  /// the author into this file to decide whether the new event clears the key.
  /// It is never consulted by production code.
  private static func isTerminalMirror(_ event: KernelLifecycleEvent) -> Bool {
    switch event {
    case .pipelineCompleted, .failed, .audioInterrupted, .asrInterrupted,
      .discarded, .noSpeech, .cancelled, .asrEmptyDespiteAudio:
      true
    case .pipelineStartingUp, .modelLoading, .recordingCommitted, .recordingStopped,
      .transcriptionStarted, .asrCompleted:
      false
    }
  }

  /// ONE generic postamble owns the terminal cleanup, so every terminal removes
  /// the take key and clears `recording.active` exactly once — including the five
  /// that had no cleanup of their own before #1846
  /// (`.pipelineCompleted`, `.failed`, `.discarded`, `.noSpeech`, `.cancelled`).
  ///
  /// "Exactly once" is the load-bearing half. The two arms that DID clear
  /// (`.audioInterrupted`, `.asrInterrupted`) had their arm-local calls removed
  /// rather than left beside the postamble; if either came back, this test fails
  /// on the count, not on a missing call.
  @Test("every terminal removes the take key and clears recording state exactly once")
  func everyTerminalClearsTheTakeKeyExactlyOnce() {
    let events = Self.allEvents
    #expect(events.count == 14, "one representative per KernelLifecycleEvent case")

    let terminals = events.filter { Self.isTerminalMirror($0) }
    #expect(terminals.count == 8, "the closed terminal set `terminalStateLabel` recognises")

    for event in events {
      let recorder = Recorder()
      let telemetryState = KernelTelemetryState()
      telemetryState.resetForNewSession(takeID: Self.takeA, polishEnabled: false)
      let context = KernelSessionContext()
      context.config = .testDefault()
      let sink = makeSink(recorder: recorder, context: context, telemetryState: telemetryState)

      sink.emit(event)

      let removals = recorder.takeIDUpdates.filter { $0 == nil }
      let inactive = recorder.recordingStates.filter { !$0.active }

      if Self.isTerminalMirror(event) {
        #expect(
          removals.count == 1,
          "\(event) is a terminal and must remove the take key exactly once, got \(removals.count)"
        )
        #expect(
          inactive.count == 1,
          """
          \(event) is a terminal and must clear recording.active exactly once, got \
          \(inactive.count). More than one means an arm-local clear survived beside \
          the postamble; zero means the postamble did not run.
          """)
        // The removal is LAST: the terminal event's own emission still has to
        // carry the key, so the clear cannot precede it.
        #expect(
          recorder.takeIDUpdates.last == .some(.none),
          "\(event) must remove the key after its own emission, not before")
      } else {
        #expect(
          removals.isEmpty,
          "\(event) is not a terminal and must not remove the take key")
      }
    }
  }

  /// The key is established BEFORE anything is emitted, on every event rather
  /// than only on the start one.
  ///
  /// This is not defensive. `withObservationTracking` is not a lossless queue:
  /// `KernelHeartPathTelemetryObserver.handleObservationChange` dispatches every
  /// coalesced delta from one fire, so the sink can legitimately receive a
  /// terminal without ever having received the start event. If the tag were set
  /// only at the start, that fire's error would land untagged — and an untagged
  /// error is exactly the one worth attributing.
  @Test("the take key is established before any emission, even on a coalesced terminal")
  func takeKeyIsEstablishedBeforeAnyEmission() {
    let recorder = Recorder()
    let telemetryState = KernelTelemetryState()
    telemetryState.resetForNewSession(takeID: Self.takeA, polishEnabled: false)
    // An interrupted session, so the pre-switch counter fires too — that counter
    // runs before the event-specific arm and must also be inside the tagged window.
    telemetryState.interruptionCause = .engineLost
    let sink = makeSink(recorder: recorder, telemetryState: telemetryState)

    // No start event was ever delivered: this is the coalesced case.
    sink.emit(.failed(.asrFailed))

    #expect(
      recorder.timeline.first == "take:set:\(Self.takeA)",
      "the key must be the FIRST thing that happens, got timeline \(recorder.timeline)")
    #expect(recorder.timeline.contains("interruptionCounter:failed"))
    #expect(recorder.timeline.contains { $0.hasPrefix("captureError:") })
    // The postamble's own order: remove the key, then clear capture state. Both
    // are after every emission, which is the point.
    #expect(
      Array(recorder.timeline.suffix(2)) == ["take:remove", "recordingState:false"],
      "the postamble must close the window last, got timeline \(recorder.timeline)")
  }

  /// The take key survives capture stop, is still live for a POST-CAPTURE error,
  /// and only then is removed. `KernelTelemetryState.takeID` deliberately KEEPS its
  /// value past the terminal so late work stays attributable in the state object;
  /// only the Sentry scope is cleared. Asserting both halves stops a future "tidy
  /// up" from adding a second clearer there, which would blank the key while the
  /// highest-volume errors are still being raised.
  ///
  /// The post-capture half is the whole reason the key is tied to the kernel take
  /// rather than to capture. `recording.active` clears at the `.recordingStopped`
  /// marker, but polish and paste run after that — and `polish_provider_failed` is
  /// one of our highest-volume Sentry issues. A capture-scoped key would have left
  /// exactly the errors most worth joining without one.
  ///
  /// An ordered list of writes cannot prove that. It shows the writes happened,
  /// not that an error landed inside the window they open, so this asserts against
  /// `effectiveTakeID` — the value a real Sentry event emitted at that instant
  /// would carry.
  @Test("the take key survives capture stop through a post-capture error, then is removed")
  func takeKeyLifetime() {
    let recorder = Recorder()
    let telemetryState = KernelTelemetryState()
    let sink = makeSink(recorder: recorder, telemetryState: telemetryState)

    // Before any session: no key exists, so the seam is told to REMOVE rather
    // than handed a placeholder.
    sink.emit(.transcriptionStarted)
    #expect(recorder.takeIDUpdates == [nil])
    #expect(recorder.effectiveTakeID == nil)

    telemetryState.resetForNewSession(takeID: Self.takeA, polishEnabled: false)

    // Capture has stopped; the kernel take has NOT concluded.
    sink.emit(.recordingStopped)
    #expect(recorder.effectiveTakeID == Self.takeA)
    #expect(telemetryState.takeID == Self.takeA)

    // A post-capture error must observe the exact key, before the postamble.
    sink.emit(.failed(.asrFailed))
    #expect(
      recorder.timeline.contains("captureError:transcription:take:\(Self.takeA)"),
      """
      the post-capture error must be emitted while the take key is still live. \
      Timeline was \(recorder.timeline).
      """)

    // Removed only after that error, so a later unrelated event in this process
    // cannot inherit the concluded take.
    #expect(recorder.takeIDUpdates == [nil, Self.takeA, Self.takeA, nil])
    #expect(recorder.effectiveTakeID == nil)

    // The routing projection deliberately outlives the scope clear, so
    // concluded-session consumers can still read it.
    #expect(telemetryState.takeID == Self.takeA)

    telemetryState.resetForNewSession(takeID: Self.takeB, polishEnabled: true)
    #expect(telemetryState.takeID == Self.takeB, "a reset replaces the id")
    sink.emit(.transcriptionStarted)
    #expect(recorder.takeIDUpdates == [nil, Self.takeA, Self.takeA, nil, Self.takeB])
    #expect(recorder.effectiveTakeID == Self.takeB)
  }

  /// The `updateTakeID` seam defaults to INERT, so direct sink constructions that
  /// omit it do not mutate the real Sentry scope. The production factory wiring is
  /// therefore what activates this feature, and a dropped line would leave it
  /// tested, documented and dead with every test above still green —
  /// `a-guard-nothing-arms-is-not-a-guard`.
  ///
  /// Existing integration tests DO construct drivers through that factory, so this
  /// is not a claim that nothing reaches production wiring. They neither expose
  /// this injected seam nor safely observe the process-global Sentry tag, so they
  /// cannot detect the dropped line. This source check proves only that the
  /// production wiring is present, and it is checked in both directions below so an
  /// empty result cannot read as a pass.
  @Test("the production factory wires the take key, so the inert default is never shipped")
  func productionFactoryWiresTheTakeKey() throws {
    let factory = try Self.pipelineSourceFile("KernelDictationDriverFactory.swift")

    let wiring = try Regex(
      #"updateTakeID:\s*\{\s*takeID in\s*\n\s*SentryBreadcrumb\.updateTakeID\(takeID\)"#)
    #expect(
      factory.firstMatch(of: wiring) != nil,
      """
      KernelDictationDriverFactory no longer wires `updateTakeID` to \
      SentryBreadcrumb. The sink's default is inert, so dictation.take_id would \
      never be set in production while every other #1846 test stayed green. \
      Restore the wiring, or give the sink a real default again.
      """)

    // Positive control on the instrument itself: the same pattern must NOT match a
    // string it should not match. Without this, a regex that can never match
    // anything would fail loudly above, but a regex that matches EVERYTHING would
    // pass silently.
    #expect("updateTakeID: { _ in },".firstMatch(of: wiring) == nil)
  }

  // MARK: - Take key routed onto the two sink-owned PostHog events (#1846 chunk 5)

  /// `dictation.invoked` is the event that opens a take, so its take key is what
  /// lets a Sentry error be traced back to the dictation the user actually started.
  @Test("dictation.invoked carries the take key of the session that produced it")
  func dictationInvokedCarriesTheTakeKey() {
    let recorder = Recorder()
    let telemetryState = KernelTelemetryState()
    telemetryState.resetForNewSession(takeID: Self.takeA, polishEnabled: false)
    let context = KernelSessionContext()
    context.config = .testDefault(inputMode: .pushToTalk, triggerSource: .pttHotkey)
    let sink = makeSink(recorder: recorder, context: context, telemetryState: telemetryState)

    sink.emit(.recordingCommitted(isStreaming: false))

    #expect(
      recorder.dictationsInvoked == [
        .init(
          triggerSource: "ptt_hotkey", inputMode: "pushToTalk", targetApp: nil,
          takeID: Self.takeA)
      ])
  }

  /// The counter that gives salvage a denominator has to name WHICH take was
  /// interrupted, or a Bluetooth-drop investigation can count interruptions but
  /// cannot tie any of them to the errors that take raised.
  @Test("audio.capture_interrupted carries the take key of the interrupted session")
  func audioCaptureInterruptedCarriesTheTakeKey() throws {
    let recorder = Recorder()
    let telemetryState = KernelTelemetryState()
    telemetryState.resetForNewSession(takeID: Self.takeA, polishEnabled: false)
    telemetryState.interruptionCause = .engineLost
    let sink = makeSink(recorder: recorder, telemetryState: telemetryState)

    sink.emit(.pipelineCompleted)

    #expect(recorder.audioCaptureInterruptions.count == 1)
    let interruption = try #require(recorder.audioCaptureInterruptions.first)
    #expect(interruption.takeID == Self.takeA)
  }

  /// Both events must send NO take key rather than a placeholder when no session
  /// produced them. A sentinel would be indistinguishable from a real id in a query
  /// and would silently inflate any per-take count.
  @Test("both sink events omit the take key entirely when no session is in flight")
  func sinkEventsOmitTheTakeKeyWithNoSession() throws {
    let recorder = Recorder()
    // A bare state: `takeID` is nil because no session was ever accepted.
    let telemetryState = KernelTelemetryState()
    telemetryState.interruptionCause = .engineLost
    let context = KernelSessionContext()
    context.config = .testDefault()
    let sink = makeSink(recorder: recorder, context: context, telemetryState: telemetryState)

    sink.emit(.recordingCommitted(isStreaming: false))
    sink.emit(.pipelineCompleted)

    let invocation = try #require(recorder.dictationsInvoked.first)
    let interruption = try #require(recorder.audioCaptureInterruptions.first)
    #expect(invocation.takeID == nil)
    #expect(interruption.takeID == nil)
    // Both events still fired — the absent key must not suppress the emission.
    #expect(recorder.dictationsInvoked.count == 1)
    #expect(recorder.audioCaptureInterruptions.count == 1)
  }

  /// Resolve a `Sources/EnviousWisprPipeline` file from this test file's own path.
  /// `#filePath` rather than a working-directory guess: a filtered run's cwd is
  /// the harness's, not the repo root.
  private static func pipelineSourceFile(_ name: String) throws -> String {
    let testFile = URL(fileURLWithPath: #filePath)
    // .../Tests/EnviousWisprTests/Pipeline/<this file>
    let repoRoot =
      testFile
      .deletingLastPathComponent()  // Pipeline
      .deletingLastPathComponent()  // EnviousWisprTests
      .deletingLastPathComponent()  // Tests
      .deletingLastPathComponent()  // repo root
    let source =
      repoRoot
      .appendingPathComponent("Sources/EnviousWisprPipeline")
      .appendingPathComponent(name)
    return try String(contentsOf: source, encoding: .utf8)
  }
}

/// #5414: only Whisper names its backend in capture-failure extras.
@MainActor @Suite(.tags(.observabilityContract))
struct KernelLifecycleCaptureFailureBackendTests {
  @Test("Whisper names itself, Parakeet sends nil")
  func backendLabel() {
    #expect(KernelLifecycleTelemetrySink.captureFailureBackend(for: .whisper) == "whisper")
    #expect(KernelLifecycleTelemetrySink.captureFailureBackend(for: .parakeet) == nil)
  }
}
