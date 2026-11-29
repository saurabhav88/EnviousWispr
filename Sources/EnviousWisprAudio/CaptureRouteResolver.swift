import CoreAudio

/// Which capture backend to use. The HAL device source is the sole backend.
public enum CaptureSourceType: Sendable {
  /// HAL-backed input source; follows the live system-default input when no
  /// target UID is supplied.
  case halDeviceInput
}

/// Machine-readable reason for the route decision. Used for telemetry.
public enum CaptureRouteReason: String, Sendable {
  case btOutputAutoInput
  case btOutputUserSelectedDevice
  case noBTAutoInput
  case noBTUserSelectedDevice
  case unknownBTAutoInput
  case unknownBTUserSelectedDevice
}

extension CaptureRouteReason {
  /// The single authority mapping a route reason to the low-cardinality
  /// `currentAudioRoute` label used by Sentry audio extras (#1376). The
  /// in-process `AudioCaptureManager` derives its `currentAudioRoute` from this,
  /// so the coarse label is not re-implemented per conformer.
  public var coarseAudioRouteLabel: String {
    switch self {
    case .noBTAutoInput, .noBTUserSelectedDevice:
      return "built_in_mic"
    case .btOutputAutoInput, .btOutputUserSelectedDevice:
      return "hal_device_input"
    case .unknownBTAutoInput, .unknownBTUserSelectedDevice:
      return "unknown"
    }
  }
}

extension CaptureRouteDecision {
  /// The changed-only predicate for the `onRouteResolved` producer (#1376):
  /// fires on the first resolution (`prior == nil`) and thereafter only when
  /// `reason` or `sourceType` differs from the prior decision. The single
  /// authority `AudioCaptureManager` uses so the changed-only semantics are
  /// defined once.
  public static func routeResolvedChanged(
    from prior: CaptureRouteDecision?, to next: CaptureRouteDecision
  ) -> Bool {
    guard let prior else { return true }
    return prior.reason != next.reason || prior.sourceType != next.sourceType
  }
}

/// The result of route resolution — tells AudioCaptureManager which source to create and why.
public struct CaptureRouteDecision: Sendable {
  public let sourceType: CaptureSourceType
  public let reason: CaptureRouteReason
  public let rationale: String
  /// Concrete device UID for HALDeviceInputSource. Nil means follow the live
  /// system-default input device at prepare time.
  public let effectiveDeviceUID: String?

  public init(
    sourceType: CaptureSourceType,
    reason: CaptureRouteReason,
    rationale: String,
    effectiveDeviceUID: String? = nil
  ) {
    self.sourceType = sourceType
    self.reason = reason
    self.rationale = rationale
    self.effectiveDeviceUID = effectiveDeviceUID
  }
}

/// Pure, zero-HAL route decision resolver backed by the cached `DeviceSnapshotState` (#4934).
///
/// Every route returns `.halDeviceInput`; the reason distinguishes Bluetooth vs non-Bluetooth
/// output and auto vs explicit device pick for telemetry only. Live `InputDeviceResolver` inside
/// `HALUnitNative.open` stays authoritative for capture binding.
struct CaptureRouteResolver: Sendable {
  /// Resolve which capture source to use from the cached snapshot state. Only `.current` snapshot
  /// facts classify Bluetooth output; `.missing` or `.stale` snapshots treat output BT as
  /// `.unknown` (explicitly distinguished in `rationale` from known `.nonBluetooth`).
  ///
  /// - Parameter preferredInputDeviceUID: User's explicit device choice. Empty = Auto.
  func resolve(
    preferredInputDeviceUID: String,
    snapshotState: DeviceSnapshotState = DeviceSnapshotState(snapshot: nil, freshness: .missing)
  ) -> CaptureRouteDecision {
    let outputBT: OutputBluetoothState =
      snapshotState.freshness == .current
      ? (snapshotState.snapshot?.defaultOutputBluetoothState ?? .unknown)
      : .unknown

    let effectiveDeviceUID = preferredInputDeviceUID.isEmpty ? nil : preferredInputDeviceUID
    let reason: CaptureRouteReason
    let rationale: String
    switch (outputBT, preferredInputDeviceUID.isEmpty) {
    case (.bluetooth, true):
      reason = .btOutputAutoInput
      rationale = "BT output active, auto input: HAL device source follows system default"
    case (.bluetooth, false):
      reason = .btOutputUserSelectedDevice
      rationale =
        "BT output active, explicit device pick: HAL device source targets \(preferredInputDeviceUID)"
    case (.nonBluetooth, true):
      reason = .noBTAutoInput
      rationale = "No BT output: HAL device source follows system default"
    case (.nonBluetooth, false):
      reason = .noBTUserSelectedDevice
      rationale = "No BT output: HAL device source targets \(preferredInputDeviceUID)"
    case (.unknown, true):
      reason = .unknownBTAutoInput
      rationale =
        "Output Bluetooth state unknown (snapshot \(snapshotState.freshness)): HAL device source follows system default"
    case (.unknown, false):
      reason = .unknownBTUserSelectedDevice
      rationale =
        "Output Bluetooth state unknown (snapshot \(snapshotState.freshness)): HAL device source targets \(preferredInputDeviceUID)"
    }

    return CaptureRouteDecision(
      sourceType: .halDeviceInput,
      reason: reason,
      rationale: rationale,
      effectiveDeviceUID: effectiveDeviceUID
    )
  }
}
