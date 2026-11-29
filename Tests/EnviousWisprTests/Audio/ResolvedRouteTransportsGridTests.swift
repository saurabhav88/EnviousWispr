import CoreAudio
import Foundation
import Testing

@testable import EnviousWisprAudio

// #1376 — locks `ResolvedRouteTransports.derive` as a total function over the
// `CaptureSourceType × CaptureRouteReason` grid: reason passthrough, fallback
// presence-iff-a-fallback-rung, capture-session-path-is-built-in-only, and the
// selection-mode split. The selected/effective TRANSPORT values depend on live
// CoreAudio device state (verified at Live UAT), so these tests assert the
// deterministic structural invariants only.
@Suite("ResolvedRouteTransports.derive — #1376")
struct ResolvedRouteTransportsGridTests {

  private func makeDecision(
    _ source: CaptureSourceType, _ reason: CaptureRouteReason
  ) -> CaptureRouteDecision {
    CaptureRouteDecision(sourceType: source, reason: reason, rationale: "test")
  }

  // #1529 — a fixed fake default device, injected via `derive`'s device-lookup
  // closures, so tests asserting a specific `effective`/`selected` label never
  // depend on which mic is actually live on the machine running the suite.
  private let fakeDefaultDeviceID = AudioDeviceID(42)

  private func fakeDefaultInputDeviceID() -> AudioDeviceID? { fakeDefaultDeviceID }
  private func fakeDefaultOutputDeviceID() -> AudioDeviceID? { nil }
  private func fakeTransportLabelForDevice(_ deviceID: AudioDeviceID) -> String? {
    deviceID == fakeDefaultDeviceID ? "built_in" : nil
  }
  private func fakeTransportLabelForUID(_ uid: String) -> String? { nil }

  @Test(
    "derive is total over the sourceType × reason grid",
    arguments: [CaptureSourceType.halDeviceInput],
    [
      CaptureRouteReason.btOutputAutoInput, .btOutputUserSelectedDevice, .noBTAutoInput,
      .noBTUserSelectedDevice, .unknownBTAutoInput, .unknownBTUserSelectedDevice,
    ])
  func totalOverGrid(source: CaptureSourceType, reason: CaptureRouteReason) {
    let r = ResolvedRouteTransports.derive(
      decision: makeDecision(source, reason),
      preferredInputDeviceIDOverride: "")

    #expect(r.routeReason == reason.rawValue)

    // No surviving reason is a backend-level fallback rung, so this is always nil.
    #expect(r.routeFallbackReason == nil)

    // Empty UIDs → Auto; no user-selected transport.
    #expect(r.inputSelectionMode == "auto")
    #expect(r.selected == "unknown")

    #expect(r.routeResolutionSource == "app_derived")
    // Totality: effective is always a non-empty label.
    #expect(!r.effective.isEmpty)
  }

  @Test("explicit Bluetooth pick under BT output: mode=explicit, route reason is unified")
  func explicitBTMicUsesUnifiedReason() {
    let r = ResolvedRouteTransports.derive(
      decision: makeDecision(.halDeviceInput, .btOutputUserSelectedDevice),
      preferredInputDeviceIDOverride: "fake-bt-uid")
    #expect(r.inputSelectionMode == "explicit")
    #expect(r.routeReason == "btOutputUserSelectedDevice")
  }

  @Test("bound HAL transport wins over live re-derivation")
  func boundHALTransportWins() {
    let r = ResolvedRouteTransports.derive(
      decision: makeDecision(.halDeviceInput, .btOutputAutoInput),
      preferredInputDeviceIDOverride: "",
      actualBoundTransport: "bluetooth")
    #expect(r.effective == "bluetooth")
    #expect(r.routeResolutionSource == "helper_reported")
  }

  @Test(
    "Auto derives effective from the DEFAULT input, never a remembered selection (cloud review P2, PR #1536)"
  )
  func autoEffectiveFromDefaultNotRememberedSelection() {
    // HAL on Auto follows the system-default input and never opens
    // selectedInputDeviceUID, so `effective` must come from the default device —
    // not a remembered pick. Here the default resolves to built_in; the
    // derivation cannot be misled by any remembered selection (it is no longer an
    // input to `derive`). #1529 — the fake default device is injected so
    // `effective == "built_in"` holds regardless of the live mic.
    let r = ResolvedRouteTransports.derive(
      decision: makeDecision(.halDeviceInput, .btOutputAutoInput),
      preferredInputDeviceIDOverride: "",
      defaultInputDeviceID: fakeDefaultInputDeviceID,
      defaultOutputDeviceID: fakeDefaultOutputDeviceID,
      transportLabelForDevice: fakeTransportLabelForDevice,
      transportLabelForUID: fakeTransportLabelForUID)
    #expect(r.inputSelectionMode == "auto")
    #expect(r.selected == "unknown")
    #expect(r.routeReason == "btOutputAutoInput")
    #expect(r.effective == "built_in")
  }

  @Test("a disconnected pinned device falls effective back to the default input")
  func disconnectedPinFallsBackToDefault() {
    // The HAL source resolves a missing pinned UID to nil and captures from
    // the system-default input, so the effective transport must match Auto, NOT
    // report "unknown".
    // #1529 — both calls inject the SAME fake default device so the comparison
    // is deterministic instead of racing two independent live CoreAudio reads.
    let disconnected = ResolvedRouteTransports.derive(
      decision: makeDecision(.halDeviceInput, .noBTUserSelectedDevice),
      preferredInputDeviceIDOverride: "fake-disconnected-uid",
      defaultInputDeviceID: fakeDefaultInputDeviceID,
      defaultOutputDeviceID: fakeDefaultOutputDeviceID,
      transportLabelForDevice: fakeTransportLabelForDevice,
      transportLabelForUID: fakeTransportLabelForUID)
    let auto = ResolvedRouteTransports.derive(
      decision: makeDecision(.halDeviceInput, .noBTAutoInput),
      preferredInputDeviceIDOverride: "",
      defaultInputDeviceID: fakeDefaultInputDeviceID,
      defaultOutputDeviceID: fakeDefaultOutputDeviceID,
      transportLabelForDevice: fakeTransportLabelForDevice,
      transportLabelForUID: fakeTransportLabelForUID)
    #expect(disconnected.effective == auto.effective)
    // The user's pick is unavailable, so `selected` stays unknown.
    #expect(disconnected.selected == "unknown")
    #expect(disconnected.inputSelectionMode == "explicit")
  }

  @Test("snapshot overload uses current snapshot and treats stale or missing as unknown")
  func snapshotOverloadRespectsFreshness() {
    let device = AudioDeviceSnapshot.Device(
      id: 42, name: "USB Mic", uid: "usb-mic-uid", inputChannelCount: 1,
      rawTransport: kAudioDeviceTransportTypeUSB)
    let snapshot = AudioDeviceSnapshot(
      listReadSucceeded: true,
      devices: [device],
      channelsComplete: true,
      identitiesComplete: true,
      resolvedAutoDeviceID: 42,
      defaultDeviceID: 42,
      defaultDeviceTransport: kAudioDeviceTransportTypeUSB,
      defaultInputDeviceUID: "usb-mic-uid",
      defaultOutputDeviceID: 99,
      defaultOutputDeviceTransport: kAudioDeviceTransportTypeBluetooth)
    let decision = makeDecision(.halDeviceInput, .btOutputUserSelectedDevice)

    let current = ResolvedRouteTransports.derive(
      decision: decision,
      preferredInputDeviceIDOverride: "usb-mic-uid",
      snapshotState: DeviceSnapshotState(snapshot: snapshot, freshness: .current))
    let stale = ResolvedRouteTransports.derive(
      decision: decision,
      preferredInputDeviceIDOverride: "usb-mic-uid",
      snapshotState: DeviceSnapshotState(snapshot: snapshot, freshness: .stale))

    #expect(current.selected == "usb")
    #expect(current.effective == "usb")
    #expect(current.outputTransport == "bluetooth")
    #expect(stale.selected == "unknown")
    #expect(stale.effective == "unknown")
    #expect(stale.outputTransport == "unknown")

    let combo = AudioDeviceSnapshot.Device(
      id: 42, name: "Combo Headset", uid: "combo-uid", inputChannelCount: 1, rawTransport: nil)
    let comboSnapshot = AudioDeviceSnapshot(
      listReadSucceeded: true, devices: [combo], channelsComplete: true, identitiesComplete: true,
      resolvedAutoDeviceID: 42, defaultDeviceID: 42, defaultDeviceTransport: nil,
      defaultInputDeviceUID: "combo-uid", defaultOutputDeviceID: 42,
      defaultOutputDeviceTransport: kAudioDeviceTransportTypeBluetooth)
    let comboDerived = ResolvedRouteTransports.derive(
      decision: decision, preferredInputDeviceIDOverride: "combo-uid",
      snapshotState: DeviceSnapshotState(snapshot: comboSnapshot, freshness: .current))
    #expect(comboDerived.outputTransport == "bluetooth")
    #expect(comboDerived.selected == "unknown" && comboDerived.effective == "unknown")
  }
}
