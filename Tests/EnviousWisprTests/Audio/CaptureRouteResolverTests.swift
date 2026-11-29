import CoreAudio
import Testing

@testable import EnviousWisprAudio

@MainActor
@Suite("CaptureRouteResolver — #1378 / #1533 cutover")
struct CaptureRouteResolverTests {
  private func snapshotState(
    outputTransport: UInt32?, freshness: SnapshotFreshness = .current
  ) -> DeviceSnapshotState {
    let snapshot = AudioDeviceSnapshot(
      listReadSucceeded: true,
      devices: [],
      channelsComplete: true,
      identitiesComplete: true,
      resolvedAutoDeviceID: 1,
      defaultDeviceID: 1,
      defaultDeviceTransport: kAudioDeviceTransportTypeBuiltIn,
      defaultInputDeviceUID: "builtin-uid",
      defaultOutputDeviceID: outputTransport == nil ? nil : 2,
      defaultOutputDeviceTransport: outputTransport)
    return DeviceSnapshotState(snapshot: snapshot, freshness: freshness)
  }

  @Test("non-BT output Auto → HAL device input, system default target")
  func nonBTOutputAutoUsesHAL() {
    let decision = CaptureRouteResolver().resolve(
      preferredInputDeviceUID: "",
      snapshotState: snapshotState(outputTransport: kAudioDeviceTransportTypeBuiltIn))

    #expect(decision.sourceType == .halDeviceInput)
    #expect(decision.reason == .noBTAutoInput)
    #expect(decision.effectiveDeviceUID == nil)
    #expect(decision.rationale.contains("No BT output"))
  }

  @Test("non-BT output explicit pick → HAL device input, carries UID")
  func nonBTOutputExplicitUsesHAL() {
    let decision = CaptureRouteResolver().resolve(
      preferredInputDeviceUID: "usb-mic",
      snapshotState: snapshotState(outputTransport: kAudioDeviceTransportTypeBuiltIn))

    #expect(decision.sourceType == .halDeviceInput)
    #expect(decision.reason == .noBTUserSelectedDevice)
    #expect(decision.effectiveDeviceUID == "usb-mic")
  }

  @Test("BT output Auto → HAL device input with nil target")
  func btOutputAutoUsesHALWithSystemDefaultTarget() {
    let decision = CaptureRouteResolver().resolve(
      preferredInputDeviceUID: "",
      snapshotState: snapshotState(outputTransport: kAudioDeviceTransportTypeBluetooth))

    #expect(decision.sourceType == .halDeviceInput)
    #expect(decision.reason == .btOutputAutoInput)
    #expect(decision.effectiveDeviceUID == nil)
  }

  @Test("BT output explicit pick → HAL device input and carries UID")
  func btOutputExplicitUsesHALWithTarget() {
    let decision = CaptureRouteResolver().resolve(
      preferredInputDeviceUID: "airpods-input",
      snapshotState: snapshotState(outputTransport: kAudioDeviceTransportTypeBluetooth))

    #expect(decision.sourceType == .halDeviceInput)
    #expect(decision.reason == .btOutputUserSelectedDevice)
    #expect(decision.effectiveDeviceUID == "airpods-input")
  }

  @Test("stale or missing snapshot treats BT output as unknown, distinct from known non-BT")
  func staleAndMissingSnapshotsAreUnknown() {
    let staleBT = CaptureRouteResolver().resolve(
      preferredInputDeviceUID: "",
      snapshotState: snapshotState(
        outputTransport: kAudioDeviceTransportTypeBluetooth, freshness: .stale))
    let missing = CaptureRouteResolver().resolve(
      preferredInputDeviceUID: "usb-mic",
      snapshotState: DeviceSnapshotState(snapshot: nil, freshness: .missing))

    #expect(staleBT.reason == .unknownBTAutoInput)
    #expect(staleBT.reason.coarseAudioRouteLabel == "unknown")
    #expect(staleBT.rationale.contains("unknown"))
    #expect(staleBT.rationale.contains("stale"))
    #expect(missing.reason == .unknownBTUserSelectedDevice)
    #expect(missing.reason.coarseAudioRouteLabel == "unknown")
    #expect(missing.rationale.contains("unknown"))
    #expect(missing.rationale.contains("missing"))
  }
}
