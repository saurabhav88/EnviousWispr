@preconcurrency import AVFoundation
import Testing

@testable import EnviousWisprAudio
@testable import EnviousWisprCore
@testable import EnviousWisprPipeline

@Suite("AudioCaptureFailureExtras")
@MainActor
struct AudioCaptureFailureExtrasTests {
  @Test("format creation failures include the originating audio source")
  func formatCreationFailureAddsSource() {
    let capture = ExtrasAudioCapture()
    capture.currentCaptureSessionID = 42
    capture.preferredInputDeviceIDOverride = "preferred-mic"

    let extras = AudioCaptureFailureExtras.build(
      error: AudioError.formatCreationFailed(
        source: "HALDeviceInputSource.startCapture.missing_forwarder"),
      audioCapture: capture,
      failureMode: "thrown_start"
    )

    #expect(
      extras["capture.error_source"] as? String
        == "HALDeviceInputSource.startCapture.missing_forwarder")
    #expect(extras["capture.source_type"] as? String == "hal_device_input")
    #expect(extras["capture.failure_mode"] as? String == "thrown_start")
    #expect(extras["capture_session_id"] as? Int == 42)
    #expect(extras["capture.input_device_uid_preferred"] as? String == "preferred-mic")
  }

  @Test("non-audio errors omit the audio source and keep backend tag")
  func nonAudioErrorOmitsSource() {
    let extras = AudioCaptureFailureExtras.build(
      error: GenericStartError.failed,
      audioCapture: ExtrasAudioCapture(),
      failureMode: "thrown_start",
      backend: "whisper"
    )

    #expect(extras["capture.error_source"] == nil)
    #expect(extras["backend"] as? String == "whisper")
  }

  // MARK: - #1714 input-resolution attribution

  @Test("a capture-start failure carries the input resolution source")
  func failureCarriesInputResolutionSource() {
    // The failing population is the point: a fix whose own failures are
    // unattributable cannot be measured.
    let capture = ExtrasAudioCapture()
    capture.currentInputResolutionSource = "list_fallback"

    let extras = AudioCaptureFailureExtras.build(
      error: AudioError.noBuiltInMicrophoneFound,
      audioCapture: capture,
      failureMode: "no_microphone_found"
    )

    #expect(extras["capture.input_resolution_source"] as? String == "list_fallback")
  }

  @Test("nil input resolution OMITS the key entirely")
  func nilInputResolutionOmitsKey() {
    // Not NSNull, not "unknown", not an empty string — absent.
    let extras = AudioCaptureFailureExtras.build(
      error: AudioError.noBuiltInMicrophoneFound,
      audioCapture: ExtrasAudioCapture(),
      failureMode: "no_microphone_found"
    )

    #expect(extras["capture.input_resolution_source"] == nil)
    #expect(extras.keys.contains("capture.input_resolution_source") == false)
  }

  @Test("input and ROUTE resolution sources coexist with distinct values")
  func inputAndRouteResolutionSourcesCoexist() {
    // These two keys look alike and mean different things: one is WHY the input
    // device was selected, the other is how a TRANSPORT LABEL was derived.
    // Proving they coexist with different values is what stops a future reader
    // collapsing them.
    let capture = ExtrasAudioCapture()
    capture.currentInputResolutionSource = "list_fallback"
    capture.currentResolvedRoute = ResolvedRouteTransports(
      selected: "built_in",
      effective: "built_in",
      routeReason: "automatic",
      routeFallbackReason: nil,
      inputSelectionMode: "automatic",
      outputTransport: "built_in",
      routeResolutionSource: "app_derived"
    )

    let extras = AudioCaptureFailureExtras.build(
      error: AudioError.noBuiltInMicrophoneFound,
      audioCapture: capture,
      failureMode: "no_microphone_found"
    )

    #expect(extras["capture.input_resolution_source"] as? String == "list_fallback")
    #expect(extras["capture.route_resolution_source"] as? String == "app_derived")
  }

  // MARK: - #1851 the Mac's own status at the failing step

  @Test(
    "a start failure carries the Mac's status and its four-character form",
    .tags(.observabilityContract))
  func startFailureCarriesOSStatus() {
    // The kernel stores the thrown error as `any Error & StableSentryErrorIdentity`
    // (`RecordingSessionKernel` catch sites) and the sink hands THAT value to the
    // builder. Build from the same existential, not from the concrete enum.
    let thrown: any Error & StableSentryErrorIdentity = AudioError.formatCreationFailed(
      source: "HALDeviceInputSource.prepare.start", osStatus: 1_937_010_544)

    let extras = AudioCaptureFailureExtras.build(
      error: thrown, audioCapture: ExtrasAudioCapture(), failureMode: "thrown_start")

    #expect(extras["capture.error_source"] as? String == "HALDeviceInputSource.prepare.start")
    #expect(extras["capture.os_status"] as? Int == 1_937_010_544)
    #expect(extras["capture.os_status_fourcc"] as? String == "stop")
  }

  @Test(
    "a negative status is sent as a number with no four-character form",
    .tags(.observabilityContract))
  func negativeStatusHasNoFourCC() {
    let extras = AudioCaptureFailureExtras.build(
      error: AudioError.formatCreationFailed(
        source: "HALDeviceInputSource.prepare.initialize", osStatus: -10868),
      audioCapture: ExtrasAudioCapture(), failureMode: "thrown_start")

    #expect(extras["capture.os_status"] as? Int == -10868)
    #expect(extras.keys.contains("capture.os_status_fourcc") == false)
  }

  @Test("no status OMITS both keys: not zero, not NSNull", .tags(.observabilityContract))
  func absentStatusOmitsKeys() {
    let withoutStatus = AudioCaptureFailureExtras.build(
      error: AudioError.formatCreationFailed(source: "HALDeviceInputSource.prepare.converter"),
      audioCapture: ExtrasAudioCapture(), failureMode: "thrown_start")
    let otherError = AudioCaptureFailureExtras.build(
      error: GenericStartError.failed, audioCapture: ExtrasAudioCapture(),
      failureMode: "thrown_start")

    for extras in [withoutStatus, otherError] {
      #expect(extras.keys.contains("capture.os_status") == false)
      #expect(extras.keys.contains("capture.os_status_fourcc") == false)
    }
  }

  @Test("audio error keeps user-facing message stable")
  func audioErrorMessageStable() {
    let error = AudioError.formatCreationFailed(source: "unit.test")
    #expect(error.localizedDescription == "Failed to create audio format.")
    #expect(error.diagnosticSource == "unit.test")
  }

  // MARK: - #4934 cached system default input UID (zero @MainActor HAL read)

  @Test(
    "system default input UID comes from cached snapshot value (non-nil and nil)",
    .tags(.observabilityContract))
  func cachedSystemDefaultInputUIDFlowsThrough() {
    let populated = ExtrasAudioCapture()
    populated.cachedSystemDefaultInputDeviceUID = "cached-default-mic"
    let withUID = AudioCaptureFailureExtras.build(
      error: AudioError.noBuiltInMicrophoneFound,
      audioCapture: populated,
      failureMode: "no_microphone_found")
    #expect(withUID["capture.input_device_uid_system_default"] as? String == "cached-default-mic")

    let missing = ExtrasAudioCapture()
    missing.cachedSystemDefaultInputDeviceUID = nil
    let withoutUID = AudioCaptureFailureExtras.build(
      error: AudioError.noBuiltInMicrophoneFound,
      audioCapture: missing,
      failureMode: "no_microphone_found")
    #expect(withoutUID["capture.input_device_uid_system_default"] is NSNull)
    #expect(withoutUID["capture.input_device_uid_system_default"] as? String == nil)
  }
}

private enum GenericStartError: Error {
  case failed
}

@MainActor
private final class ExtrasAudioCapture: AudioCaptureInterface {
  var isCapturing: Bool = false
  var audioLevel: Float = 0
  var capturedSamples: [Float] = []
  var currentAudioRoute: String = "built_in_mic"
  var currentResolvedRoute: ResolvedRouteTransports? = nil
  /// #1714: the fake overrides the interface's `nil` default so a test can
  /// script attribution the builder must carry through.
  var currentInputResolutionSource: String? = nil
  var cachedSystemDefaultInputDeviceUID: String? = nil
  var onBufferCaptured: (@Sendable (AVAudioPCMBuffer) -> Void)?
  var onEngineInterrupted: ((EngineInterruptionCause) -> Void)?
  var onVADAutoStop: (() -> Void)?
  var onMaxDurationReached: (() -> Void)?
  var onCaptureStalled: ((CaptureStallContext) -> Void)?
  var onRouteResolved: ((CaptureRouteDecision, _ sourceTypeChanged: Bool) -> Void)?
  var currentCaptureSessionID: UInt64 = 0
  var isActivelyCapturing: Bool = false
  var captureSourceType: String = "hal_device_input"
  var selectedInputDeviceUID: String = ""
  var preferredInputDeviceIDOverride: String = ""
  var inputChannelByDeviceUID: [String: Int] = [:]
  var warmEnginePolicy: WarmEnginePolicy = .off

  func startEnginePhase(startDeadline: ContinuousClock.Instant) async throws {}
  func beginCapturePhase(recoveryPayload: Data?) async throws -> AsyncStream<AVAudioPCMBuffer> {
    AsyncStream { $0.finish() }
  }
  func startCapture() async throws -> AsyncStream<AVAudioPCMBuffer> {
    AsyncStream { $0.finish() }
  }
  func stopCapture(sessionID: UInt64) async -> CaptureResult { CaptureResult(samples: []) }
  func rebuildEngine() {}
  func retireCapturingSource(sessionID: UInt64) -> ZeroSignalRetireResult { .sourceNotRunning }
  func preWarm(startDeadline: ContinuousClock.Instant) async throws {}
  func abandonPendingStart() {}
  func abortPreWarm() {}
  func releaseUnstartedCapture() {}
  func waitForFormatStabilization(maxWait: TimeInterval, pollInterval: TimeInterval) async -> Bool {
    true
  }
  func configureVAD(autoStop: Bool, silenceTimeout: Double, sensitivity: Float, energyGate: Bool) {}
  func getSamplesSnapshot(fromIndex: Int) async -> (samples: [Float], totalCount: Int) {
    ([], 0)
  }
  func getVADSegments() async -> [SpeechSegment] { [] }
}
