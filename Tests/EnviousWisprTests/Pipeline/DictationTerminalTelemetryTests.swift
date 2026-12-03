import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprPipeline

/// #1884 chunk 2. The two events, their contracts, and the invariants that make
/// the frozen-snapshot design real rather than aspirational.
@MainActor
@Suite("Dictation terminal telemetry (#1884)")
struct DictationTerminalTelemetryTests {

  /// Captures what `emitTerminal` hands the vendor boundary.
  private final class Recorder {
    var terminals: [(takeID: String, backend: String, result: String, reason: String?)] = []
    var attributions: [(kind: String?, peak: Float?, transport: String?)] = []
    /// #2087. Recorded so the ordinary path can assert it stays `ordinary` —
    /// an additive dimension is only safe if the existing population keeps its
    /// value.
    var dispositions: [String?] = []
    /// #2184. Four nils is the correct row for a take that ended before the
    /// conditioner ran, so this records absence as data rather than skipping it.
    var conditionings: [(raw: Int?, filtered: Int?, ratio: Double?, reason: String?)] = []
    var starts: [(takeID: String, backend: String)] = []
    /// #2664. The applied input channel per terminal; nil is "not measured".
    var inputChannels: [Int?] = []
  }

  private func makeSink(_ recorder: Recorder) -> KernelLifecycleTelemetrySink {
    KernelLifecycleTelemetrySink(
      backend: .parakeet,
      audioCapture: FakeAudioCapture(),
      context: KernelSessionContext(),
      captureTelemetry: CaptureTelemetryState(),
      telemetryState: KernelTelemetryState(),
      dictationStarted: { takeID, backend, _ in
        recorder.starts.append((takeID, backend))
      },
      dictationTerminal: {
        takeID, backend, result, reason, kind, effectiveTransport, _, _, _, _, peak, _, _, _,
        inputChannel, vadRaw, vadFiltered, vadRatio, vadReason, disposition, _, _ in
        recorder.terminals.append((takeID, backend, result, reason))
        recorder.attributions.append((kind, peak, effectiveTransport))
        recorder.inputChannels.append(inputChannel)
        recorder.dispositions.append(disposition)
        recorder.conditionings.append((vadRaw, vadFiltered, vadRatio, vadReason))
      }
    )
  }

  private func snapshot(
    _ outcome: RecordingOutcome,
    attribution: KernelSignalAttributionTelemetry? = nil
  ) -> KernelTerminalTelemetrySnapshot {
    KernelTerminalTelemetrySnapshot(
      takeID: "TAKE-A", backend: "parakeet", outcome: outcome, signalAttribution: attribution,
      modelAttribution: nil)
  }

  // MARK: - The seven terminals

  /// #2087: the additive dimension has to actually reach the row, and the
  /// existing population has to keep its old value.
  ///
  /// Both halves matter. A disposition that never arrives makes the claimed
  /// disaggregation fiction; one that arrives on ordinary dictations too would
  /// relabel every historical row's successor and break the comparison it was
  /// added to enable.
  @Test("the terminal row carries the session's delivery disposition")
  func terminalCarriesDeliveryDisposition() {
    let recorder = Recorder()
    let sink = makeSink(recorder)

    sink.emitTerminal(snapshot(.completed))
    #expect(
      recorder.dispositions == ["ordinary"],
      "an ordinary dictation keeps the value every existing row has")

    var held = snapshot(.completed)
    held.deliveryDisposition = .escapeRecovery
    sink.emitTerminal(held)
    #expect(
      recorder.dispositions == ["ordinary", "escape_recovery"],
      "and a held recovery is distinguishable without touching `result`")
    #expect(
      recorder.terminals.map(\.result) == ["completed", "completed"],
      "the eight-label result vocabulary is unchanged, which is why this is additive")
  }

  @Test("every terminal emits exactly one row with its expected label")
  func everyTerminalEmitsItsLabel() {
    let cases: [(RecordingOutcome, String)] = [
      (.completed, "completed"),
      (.failed(.asrFailed), "failed"),
      (.cancelled, "cancelled"),
      (.discarded(.tooShort), "discarded"),
      (.noSpeech(.vadGate), "no_speech"),
      (.audioInterrupted(.deviceRemoved), "audio_interrupted"),
      (.asrInterrupted(wasRecording: true), "asr_interrupted"),
      // #1920: its own eighth value. Countability for this class lives HERE, on
      // the terminal row that already carries device, transports, the energy
      // triple, duration and take_id — no second overlapping event is minted.
      (.asrEmptyDespiteAudio, "asr_empty_despite_audio"),
    ]
    for (outcome, expected) in cases {
      let recorder = Recorder()
      makeSink(recorder).emitTerminal(snapshot(outcome))
      #expect(recorder.terminals.count == 1, "\(outcome) must emit exactly one row")
      #expect(recorder.terminals.first?.result == expected)
    }
  }

  /// Every outcome, with the reason each one owes. `result` and `reason` are both
  /// read from the SAME projection, so a `failed` row without a reason is a
  /// contradiction rather than a gap — which is what `.noTransport` shipped as
  /// until the whole-diff review caught it: it projects to
  /// `.failed(.noAudioCaptured)`, so an outcome-side match labelled it `failed`
  /// and then found no reason to attach, hiding it from every reason-keyed count.
  @Test("a failed row always carries a reason, and among the rest only an interference cancel does")
  func failedAlwaysCarriesItsReason() {
    let cases: [(RecordingOutcome, String, String?)] = [
      (.completed, "completed", nil),
      (.failed(.asrFailed), "failed", "asr_failed"),
      (.cancelled, "cancelled", nil),
      (.discarded(.tooShort), "discarded", nil),
      (.noSpeech(.vadGate), "no_speech", nil),
      (.audioInterrupted(.deviceRemoved), "audio_interrupted", nil),
      (.asrInterrupted(wasRecording: true), "asr_interrupted", nil),
      (.noTransport, "failed", "no_audio_captured"),
      // #1920: NOT a failure, so no reason — and the row is still countable by
      // its own `result`. This is the assertion that keeps the "only failed rows
      // carry a reason" contract true after adding the eighth value.
      (.asrEmptyDespiteAudio, "asr_empty_despite_audio", nil),
    ]
    for (outcome, expectedResult, expectedReason) in cases {
      let recorder = Recorder()
      makeSink(recorder).emitTerminal(snapshot(outcome))
      #expect(recorder.terminals.first?.result == expectedResult, "\(outcome) result")
      #expect(recorder.terminals.first?.reason == expectedReason, "\(outcome) reason")
      #expect(
        (recorder.terminals.first?.result == "failed")
          == (recorder.terminals.first?.reason != nil),
        "\(outcome): a failed row without a reason is unqueryable")
    }
    // #3544 P4: the one non-failed reason. A cancel from other-key interference names itself; an
    // ordinary cancel (above) stays reason-less, so every shipped cancel chart is unchanged.
    let recorder = Recorder()
    var interference = snapshot(.cancelled)
    interference.cancelReason = .otherKeyDismissed
    makeSink(recorder).emitTerminal(interference)
    #expect(recorder.terminals.first?.result == "cancelled")
    #expect(recorder.terminals.first?.reason == "other_key_dismissed")
  }

  /// `reason` exists only on `failed`. A reason on `cancelled` would invite a
  /// query that reads user intent as a fault.
  @Test("reason is present only for failed terminals")
  func reasonOnlyOnFailure() {
    let recorder = Recorder()
    let sink = makeSink(recorder)
    sink.emitTerminal(snapshot(.failed(.zeroSignal)))
    sink.emitTerminal(snapshot(.cancelled))
    sink.emitTerminal(snapshot(.noSpeech(.vadGate)))
    #expect(recorder.terminals[0].reason == "zero_signal")
    #expect(recorder.terminals[1].reason == nil)
    #expect(recorder.terminals[2].reason == nil)
  }

  /// The two reasons #1890 counts, in the exact spelling its queries use.
  @Test("the two signal-free reasons emit their #1890 spellings")
  func signalFreeReasonSpellings() {
    let recorder = Recorder()
    let sink = makeSink(recorder)
    sink.emitTerminal(snapshot(.failed(.zeroSignal)))
    sink.emitTerminal(snapshot(.failed(.asrEmpty)))
    #expect(recorder.terminals.map(\.reason) == ["zero_signal", "asr_empty_with_speech"])
  }

  // MARK: - Attribution, and the zero that must never be manufactured

  @Test("attribution rides along when present")
  func attributionIsCarried() {
    let recorder = Recorder()
    makeSink(recorder).emitTerminal(
      snapshot(
        .failed(.zeroSignal),
        attribution: KernelSignalAttributionTelemetry(
          inputDeviceKind: "built_in_mic", effectiveTransport: "builtin",
          selectedTransport: nil, inputSelectionMode: "auto",
          wholeBufferRMS: 0.0001, maxWindowRMS: 0.0002, peakAudioLevel: 0.0007,
          durationMs: 3200, captureNativeRateHz: 48000, captureNativeChannelCount: 1,
          captureInputChannel: 0)))
    #expect(recorder.attributions.first?.kind == "built_in_mic")
    // #2664: the applied channel rides the row; 0 is a measurement, not an omission.
    #expect(recorder.inputChannels == [0])
    #expect(recorder.attributions.first?.peak == 0.0007)
    #expect(recorder.attributions.first?.transport == "builtin")
  }

  /// A take that is not signal-free carries no attribution at all — absent, not
  /// zeroed. This is the two-way control for the invariant below.
  @Test("a healthy terminal carries no attribution fields")
  func healthyTerminalHasNoAttribution() {
    let recorder = Recorder()
    makeSink(recorder).emitTerminal(snapshot(.completed))
    #expect(recorder.attributions.first?.kind == nil)
    #expect(recorder.attributions.first?.peak == nil)
  }

  /// The invariant #1809 bought with real pain: a MISSING peak must stay
  /// missing, because an exact zero is the signature of a digitally dead
  /// channel. Both directions asserted — absent stays absent, and a genuine 0.0
  /// still travels, because that reading IS the finding.
  @Test("a missing peak omits; a measured exact zero is preserved")
  func peakNeverManufacturesAZero() {
    let missing = Recorder()
    makeSink(missing).emitTerminal(
      snapshot(
        .failed(.zeroSignal),
        attribution: KernelSignalAttributionTelemetry(
          inputDeviceKind: nil, effectiveTransport: nil, selectedTransport: nil,
          inputSelectionMode: nil, wholeBufferRMS: nil, maxWindowRMS: nil,
          peakAudioLevel: nil, durationMs: nil, captureNativeRateHz: nil,
          captureNativeChannelCount: nil, captureInputChannel: nil)))
    #expect(missing.attributions.first?.peak == nil, "a missing reading must never become 0")
    // `[Int?]`: the row is present and carries nil, so compare the array, not `.first`.
    #expect(missing.inputChannels == [nil], "an unmeasured channel must never become 0")

    let measuredZero = Recorder()
    makeSink(measuredZero).emitTerminal(
      snapshot(
        .failed(.zeroSignal),
        attribution: KernelSignalAttributionTelemetry(
          inputDeviceKind: nil, effectiveTransport: nil, selectedTransport: nil,
          inputSelectionMode: nil, wholeBufferRMS: nil, maxWindowRMS: nil,
          peakAudioLevel: 0.0, durationMs: nil, captureNativeRateHz: nil,
          captureNativeChannelCount: nil, captureInputChannel: 1)))
    #expect(measuredZero.inputChannels == [1], "a chosen Input 2 (channel 1) travels")
    #expect(
      measuredZero.attributions.first?.peak == 0.0,
      "a MEASURED zero is the diagnostic finding and must survive")
  }

  // MARK: - The identity race this design exists to remove

  /// Take B may already be running by the time take A's row is rendered. The
  /// snapshot must therefore be sufficient on its own: rendering reads it and
  /// nothing else, so nothing take B does can change what take A reported.
  @Test("a snapshot renders identically regardless of later state")
  func snapshotIsSelfSufficient() {
    let recorder = Recorder()
    let sink = makeSink(recorder)
    let takeA = snapshot(.failed(.zeroSignal))
    // Emit twice with an unrelated terminal in between, standing in for take B
    // having moved the world on.
    sink.emitTerminal(takeA)
    sink.emitTerminal(snapshot(.completed))
    sink.emitTerminal(takeA)
    #expect(recorder.terminals[0].takeID == "TAKE-A")
    #expect(recorder.terminals[0].result == "failed")
    #expect(
      recorder.terminals[2].takeID == recorder.terminals[0].takeID,
      "the same snapshot must render the same row, whatever happened in between")
    #expect(recorder.terminals[2].result == recorder.terminals[0].result)
  }

  // MARK: - The denominator

  @Test("acceptance emits exactly one started row carrying the same identity")
  func acceptanceEmitsTheDenominator() {
    let recorder = Recorder()
    makeSink(recorder).acceptSession(takeID: "TAKE-A", model: nil)
    #expect(recorder.starts.count == 1)
    #expect(recorder.starts.first?.takeID == "TAKE-A")
    #expect(recorder.starts.first?.backend == "parakeet")
  }

  // MARK: - #2184 VAD conditioning relay

  /// The sink forwards whatever the snapshot carries, both ways. This proves
  /// RELAY only: the kernel deciding the value is one link upstream and has its
  /// own suite, because a mutation at the kernel's construction site survives
  /// every test on this side of the boundary.
  @Test("a snapshot's VAD conditioning reaches the terminal row")
  func vadConditioningReachesTheRow() {
    let recorder = Recorder()
    var snap = snapshot(.completed)
    snap.vadConditioning = KernelVADConditioningTelemetry(
      rawSampleCount: 48_000, filteredSampleCount: 12_000, conditioningReason: "filtered")
    makeSink(recorder).emitTerminal(snap)

    let row = try? #require(recorder.conditionings.first)
    #expect(row?.raw == 48_000)
    #expect(row?.filtered == 12_000)
    #expect(row?.ratio == 0.25)
    #expect(row?.reason == "filtered")
  }

  /// The absence has to survive too. A take that concluded before conditioning
  /// must report nothing rather than a manufactured ratio, which would read as
  /// "the VAD kept everything" about audio the VAD never saw.
  @Test("a take with no conditioning reports nothing rather than a default")
  func missingConditioningOmitsRatherThanDefaults() {
    let recorder = Recorder()
    makeSink(recorder).emitTerminal(snapshot(.completed))

    let row = try? #require(recorder.conditionings.first)
    #expect(row?.raw == nil)
    #expect(row?.filtered == nil)
    #expect(row?.ratio == nil)
    #expect(row?.reason == nil)
  }
}
