import CoreAudio
import EnviousWisprAudio
import Foundation
import os

// #1413 — the seams `OtherAudioHold` drives. The LIVE implementations (CoreAudio
// output writes, Apple events to Music/Spotify) live in `EnviousWisprDesktopEffects`
// and are chosen in `LiveApplication`; this module and the unit-test target only
// ever see these protocols, for the same reason `DesktopHotkeyEffects` exists:
// a suite must never lower the developer's speakers or pause their Spotify.

/// A logical control shape only. The same Bluetooth UID can expose two music
/// channels or a single call control, even at exactly the same slider value.
package enum OutputControlLayout: String, Codable, Sendable {
  case shared, channels, unknown
}

/// A scoped, off-main observation. The main-actor apply only reads its invalidation
/// latch. Releasing the witness retires the observation on the effect's queue.
package struct OutputControlWitness: Sendable {
  let device: OutputDeviceIdentity
  package let isCurrent: @Sendable () -> Bool

  package init(device: OutputDeviceIdentity, isCurrent: @escaping @Sendable () -> Bool) {
    self.device = device
    self.isCurrent = isCurrent
  }
}

@MainActor
package protocol ManagedOutputObserving: OutputVolumeControlling {
  func observeSharedControls(of device: OutputDeviceIdentity) async -> OutputControlWitness?
  func readCueOutput(_ reply: @escaping @MainActor @Sendable (String?) -> Void)
  /// Direct virtual-main read after a setter that has already checked capability.
  func readWrittenVolume(of device: AudioDeviceID) -> OutputPropertyRead<Float>
}

/// The original values of the default output device, captured before any write.
/// `nil` means the device exposes no such (settable) property, which is a fact
/// about the device, not a read failure.
package struct OutputVolumeSnapshot: Codable, Equatable, Sendable {
  package var deviceUID: String
  package var volume: Float?
  package var muted: Bool?
  package var layout: OutputControlLayout?

  package init(
    deviceUID: String, volume: Float? = nil, muted: Bool? = nil, layout: OutputControlLayout? = nil
  ) {
    self.layout = layout
    self.deviceUID = deviceUID
    self.volume = volume
    self.muted = muted
  }

  package init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    deviceUID = try c.decode(String.self, forKey: .deviceUID)
    volume = try c.decodeIfPresent(Float.self, forKey: .volume)
    muted = try c.decodeIfPresent(Bool.self, forKey: .muted)
    // An unrecognizable witness still names a possible write. Keep the record.
    layout = c.contains(.layout) ? (try? c.decode(OutputControlLayout.self, forKey: .layout)) ?? .unknown : nil
  }

  func matches(_ value: Float, _ reference: Float, tolerance: Float) -> Bool {
    guard layout != nil else { return abs(value - reference) <= tolerance }
    // Preserve small user edits. Permit only Float roundoff on the same control.
    return (0...1).contains(value) && (0...1).contains(reference)
      && abs(value - reference) <= 4 * max(value.ulp, reference.ulp)
  }
}

/// A CoreAudio property read is three-valued. `unsupported` (the device has no
/// settable property of that kind) and `unreadable` (the read itself failed) are
/// different facts and must never collapse into one another or into a fabricated
/// zero or `false`.
package enum OutputPropertyRead<Value: Equatable & Sendable>: Equatable, Sendable {
  case value(Value)
  case unsupported
  case unreadable
}

/// A device's identity for the record and for telemetry shape. `transportTypeRaw`
/// is the CoreAudio transport constant; the hold maps it through the existing
/// `AudioDeviceEnumerator.transportLabel(forTransportType:)` vocabulary, so this
/// module owns no second label table.
package struct OutputDeviceIdentity: Equatable, Sendable {
  package var id: AudioDeviceID
  package var uid: String
  package var transportTypeRaw: UInt32?
  package init(id: AudioDeviceID, uid: String, transportTypeRaw: UInt32?) {
    self.id = id
    self.uid = uid
    self.transportTypeRaw = transportTypeRaw
  }
}

/// Reads and writes of the OUTPUT scope of an output device. Writes are desktop
/// effects; the live conformer is `LiveOutputVolumeEffects` in DesktopEffects.
@MainActor
package protocol OutputVolumeControlling: AnyObject {
  /// UID and transport of a device id (the hold reads the DEFAULT output id
  /// through `AudioDeviceEnumerator`, the existing authority).
  func identity(of device: AudioDeviceID) -> OutputDeviceIdentity?
  /// Resolves a device by UID across ALL devices, including output-only ones.
  /// (`AudioDeviceEnumerator.deviceID(forUID:)` enumerates inputs only and is
  /// not this function.)
  func device(forUID uid: String) -> AudioDeviceID?
  func readVolume(of device: AudioDeviceID) -> OutputPropertyRead<Float>
  func readMute(of device: AudioDeviceID) -> OutputPropertyRead<Bool>
  /// Returns false when the write was refused or reported an error.
  func setVolume(_ volume: Float, of device: AudioDeviceID) -> Bool
  func setMute(_ muted: Bool, of device: AudioDeviceID) -> Bool
  /// A managed setter checks the latch *after* its capability probe.
  func setVolume(_ volume: Float, of device: AudioDeviceID, witness: OutputControlWitness?) -> Bool
  func setMute(_ muted: Bool, of device: AudioDeviceID, witness: OutputControlWitness?) -> Bool
  /// #4971: Off-main conditional restore transaction (`reading` -> `writing`/`abandoned`).
  func restore(
    _ request: OutputRestoreRequest,
    completion: @escaping @MainActor @Sendable (OutputRestoreResult) -> Void
  )
}

extension OutputVolumeControlling {
  /// Record the actual (possibly rounded) level in the same turn as the
  /// accepted write. The retry replaces redundant capability probes. Never
  /// repeat the write or infer its result from a nearby value at stop.
  func volumeAfterApply(
    of device: AudioDeviceID, witness: OutputControlWitness?
  ) -> OutputPropertyRead<Float> {
    guard let witness else { return readVolume(of: device) }
    guard let managed = self as? any ManagedOutputObserving,
      witness.device.id == device, witness.isCurrent() else { return .unreadable }
    let first = managed.readWrittenVolume(of: device)
    guard witness.isCurrent() else { return .unreadable }
    guard first == .unreadable else { return first }
    let second = managed.readWrittenVolume(of: device)
    return witness.isCurrent() ? second : .unreadable
  }

  package func setVolume(
    _ volume: Float, of device: AudioDeviceID, witness: OutputControlWitness?
  ) -> Bool {
    witness?.isCurrent() != false && setVolume(volume, of: device)
  }

  package func setMute(
    _ muted: Bool, of device: AudioDeviceID, witness: OutputControlWitness?
  ) -> Bool {
    witness?.isCurrent() != false && setMute(muted, of: device)
  }
}

/// Three-state abandonment phase for one in-flight restore transaction (#4971).
/// Only `.reading` may transition to `.writing` (hardware setter) or `.abandoned`.
package final class OutputRestorePhase: @unchecked Sendable {
  private enum State {
    case reading
    case writing
    case abandoned
  }

  private let state = OSAllocatedUnfairLock(initialState: State.reading)

  package init() {}

  /// Moves `.reading` -> `.writing`; returns `true` when writing may proceed, or `false` if already `.abandoned`.
  package func tryBeginWrite() -> Bool {
    state.withLock { current in
      switch current {
      case .reading:
        current = .writing
        return true
      case .writing:
        return true
      case .abandoned:
        return false
      }
    }
  }

  /// Moves `.reading` -> `.abandoned`; returns `false` once hardware writes have begun (`.writing`) or already abandoned.
  package func abandonIfReading() -> Bool {
    state.withLock { current in
      switch current {
      case .reading:
        current = .abandoned
        return true
      case .writing, .abandoned:
        return false
      }
    }
  }

  package var wasAbandoned: Bool {
    state.withLock { $0 == .abandoned }
  }
}

package struct OutputRestoreResult: Equatable, Sendable {
  package let volume: OtherAudioPropertyDisposition
  package let mute: OtherAudioPropertyDisposition
  package let foundDevice: Bool
  package let wasAbandoned: Bool
  package let confirmedRestored: Bool

  package init(
    volume: OtherAudioPropertyDisposition,
    mute: OtherAudioPropertyDisposition,
    foundDevice: Bool,
    wasAbandoned: Bool,
    confirmedRestored: Bool
  ) {
    self.volume = volume
    self.mute = mute
    self.foundDevice = foundDevice
    self.wasAbandoned = wasAbandoned
    self.confirmedRestored = confirmedRestored
  }
}

/// Pure off-main restore transaction (#4971): runs lookup, capability probe, final UID validation,
/// fresh read, phase transition, and raw write + immediate raw read-back against injected HAL primitives.
/// Note: CoreAudio exposes no atomic compare-and-set across get + set.
package struct OutputRestoreRequest: Sendable {
  package var original: OutputVolumeSnapshot
  package var volume: OtherAudioPropertyDisposition
  package var mute: OtherAudioPropertyDisposition
  package var appliedVolume: Float?
  package var appliedMute: Bool?
  package var intendedVolume: Float?
  package var intendedMute: Bool?
  package var tolerance: Float
  package var isOrphan: Bool
  package var phase: OutputRestorePhase

  package init(
    original: OutputVolumeSnapshot,
    volume: OtherAudioPropertyDisposition,
    mute: OtherAudioPropertyDisposition,
    appliedVolume: Float?,
    appliedMute: Bool?,
    intendedVolume: Float?,
    intendedMute: Bool?,
    tolerance: Float,
    isOrphan: Bool,
    phase: OutputRestorePhase
  ) {
    self.original = original
    self.volume = volume
    self.mute = mute
    self.appliedVolume = appliedVolume
    self.appliedMute = appliedMute
    self.intendedVolume = intendedVolume
    self.intendedMute = intendedMute
    self.tolerance = tolerance
    self.isOrphan = isOrphan
    self.phase = phase
  }

  package func perform(
    deviceForUID: (String) -> AudioDeviceID?,
    currentUID: (AudioDeviceID) -> String?,
    prepareVolume: (AudioDeviceID) -> Bool,
    prepareMute: (AudioDeviceID) -> Bool,
    readVolume: (AudioDeviceID) -> OutputPropertyRead<Float>,
    readMute: (AudioDeviceID) -> OutputPropertyRead<Bool>,
    setVolume: (Float, AudioDeviceID) -> Bool,
    setMute: (Bool, AudioDeviceID) -> Bool,
    controlLayout: (AudioDeviceID) -> OutputControlLayout? = { _ in nil }
  ) -> OutputRestoreResult {
    func pending(found: Bool) -> OutputRestoreResult {
      OutputRestoreResult(
        volume: volume, mute: mute, foundDevice: found, wasAbandoned: phase.wasAbandoned,
        confirmedRestored: false)
    }

    let managed = original.layout != nil
    // On a managed output a lost immediate read-back still gets the same
    // guarded check at live stop that a subsequent recovery would perform.
    let reconcile = isOrphan || managed
    let volumeActive = reconcile ? volume.blocksRetirement : volume == .applied
    let muteActive = reconcile ? mute.blocksRetirement : mute == .applied

    var outVolume = (!reconcile && volume == .appliedUnconfirmed) ? .unresolved : volume
    var outMute = (!reconcile && mute == .appliedUnconfirmed) ? .unresolved : mute

    guard volumeActive || muteActive else {
      return OutputRestoreResult(
        volume: outVolume, mute: outMute, foundDevice: true,
        wasAbandoned: phase.wasAbandoned,
        confirmedRestored: !phase.wasAbandoned && outVolume != .unresolved && outMute != .unresolved)
    }

    guard let device = deviceForUID(original.deviceUID) else {
      if managed { return pending(found: false) }
      return OutputRestoreResult(
        volume: volumeActive ? .skippedDeviceGone : outVolume,
        mute: muteActive ? .skippedDeviceGone : outMute,
        foundDevice: false,
        wasAbandoned: phase.wasAbandoned,
        confirmedRestored: false)
    }

    // The saved record decides. One without a layout was written outside a profile
    // change (#5416), so the UID and applied-value checks below protect it, as they
    // do on every other output. Only a record that carries a layout needs it back.
    func sameControls() -> Bool {
      !managed || (original.layout == .shared && controlLayout(device) == .shared
        && currentUID(device) == original.deviceUID)
    }
    guard sameControls() else { return pending(found: true) }

    var pendingVolume: Float?
    var pendingMute: Bool?
    var expectedVolume: Float?
    var expectedMute: Bool?
    var uidMismatch = false

    if volumeActive {
      if let targetVolume = original.volume, prepareVolume(device) {
        if let actualUID = currentUID(device) {
          if actualUID == original.deviceUID {
            switch readVolume(device) {
            case .value(let current):
              let reference = volume == .applied ? appliedVolume : intendedVolume
              if managed, volume == .appliedUnconfirmed,
                original.matches(current, targetVolume, tolerance: tolerance) {
                outVolume = .restored
              } else if let reference {
                if managed, !((0...1).contains(current) && (0...1).contains(reference)
                  && (0...1).contains(targetVolume)) {
                  return pending(found: true)
                }
                if original.matches(current, reference, tolerance: tolerance) {
                  expectedVolume = reference
                  pendingVolume = targetVolume
                } else {
                  // A quantized apply with lost read-back cannot be distinguished
                  // from a manual edit using the intended value alone.
                  if managed && volume == .appliedUnconfirmed {
                    return pending(found: true)
                  }
                  outVolume = .skippedUserChanged
                }
              } else {
                outVolume = .unresolved
              }
            case .unsupported, .unreadable:
              outVolume = .unresolved
            }
          } else {
            uidMismatch = true
            outVolume = .skippedDeviceGone
          }
        } else {
          outVolume = .unresolved
        }
      } else {
        outVolume = .unresolved
      }
    }

    if muteActive {
      if let targetMute = original.muted, prepareMute(device) {
        if let actualUID = currentUID(device) {
          if actualUID == original.deviceUID {
            switch readMute(device) {
            case .value(let current):
              let reference = mute == .applied ? appliedMute : intendedMute
              if managed, mute == .appliedUnconfirmed, current == targetMute {
                outMute = .restored
              } else if let reference {
                if current == reference {
                  expectedMute = reference
                  pendingMute = targetMute
                } else {
                  outMute = .skippedUserChanged
                }
              } else {
                outMute = .unresolved
              }
            case .unsupported, .unreadable:
              outMute = .unresolved
            }
          } else {
            uidMismatch = true
            outMute = .skippedDeviceGone
          }
        } else {
          outMute = .unresolved
        }
      } else {
        outMute = .unresolved
      }
    }

    if managed && (uidMismatch || outVolume == .unresolved || outMute == .unresolved
      || !sameControls()) {
      return pending(found: !uidMismatch)
    }
    // The worker's layout and UID probes may themselves take time. Verify
    // ownership again as the last read, still in the abandonable phase.
    if managed, let expectedVolume {
      guard case .value(let value) = readVolume(device), (0...1).contains(value) else {
        return pending(found: true)
      }
      if !original.matches(value, expectedVolume, tolerance: tolerance) {
        guard sameControls() else { return pending(found: true) }
        pendingVolume = nil
        if volume == .appliedUnconfirmed {
          guard let target = original.volume, original.matches(value, target, tolerance: tolerance)
          else { return pending(found: true) }
          outVolume = .restored
        } else {
          outVolume = .skippedUserChanged
        }
      }
    }
    if managed, let expectedMute {
      guard case .value(let value) = readMute(device) else { return pending(found: true) }
      if value != expectedMute {
        guard sameControls() else { return pending(found: true) }
        pendingMute = nil
        outMute = mute == .appliedUnconfirmed ? .restored : .skippedUserChanged
      }
    }
    let abandonedBeforeWrite = phase.wasAbandoned
    if abandonedBeforeWrite {
      return OutputRestoreResult(
        volume: volume, mute: mute, foundDevice: !uidMismatch,
        wasAbandoned: true, confirmedRestored: false)
    }

    guard pendingVolume != nil || pendingMute != nil else {
      let noUnresolved =
        outVolume != .unresolved && outMute != .unresolved
        && (!volumeActive || outVolume == .restored || outVolume == .skippedUserChanged || outVolume == .skippedDeviceGone)
        && (!muteActive || outMute == .restored || outMute == .skippedUserChanged || outMute == .skippedDeviceGone)
      return OutputRestoreResult(
        volume: outVolume, mute: outMute, foundDevice: !uidMismatch,
        wasAbandoned: phase.wasAbandoned, confirmedRestored: noUnresolved && !phase.wasAbandoned)
    }

    guard phase.tryBeginWrite() else {
      return OutputRestoreResult(
        volume: volume, mute: mute, foundDevice: !uidMismatch,
        wasAbandoned: true, confirmedRestored: false)
    }

    var allConfirmed = true
    if let targetVolume = pendingVolume {
      if setVolume(targetVolume, device) {
        if case .value(let readBack) = readVolume(device),
          original.matches(readBack, targetVolume, tolerance: tolerance), sameControls()
        {
          outVolume = .restored
        } else {
          // Keep original recovery obligation when setter returns true without confirmed read-back (#4971).
          outVolume = volume
          allConfirmed = false
        }
      } else {
        outVolume = .unresolved
        allConfirmed = false
      }
    }

    if let targetMute = pendingMute {
      if setMute(targetMute, device) {
        if case .value(let readBack) = readMute(device), readBack == targetMute, sameControls() {
          outMute = .restored
        } else {
          // Keep original recovery obligation when setter returns true without confirmed read-back (#4971).
          outMute = mute
          allConfirmed = false
        }
      } else {
        outMute = .unresolved
        allConfirmed = false
      }
    }

    if managed && !allConfirmed { return pending(found: true) }
    return OutputRestoreResult(
      volume: outVolume, mute: outMute, foundDevice: !uidMismatch,
      wasAbandoned: false, confirmedRestored: allConfirmed && outVolume != .unresolved && outMute != .unresolved)
  }
}

/// Which mechanism answered a pause (#1413 v1.1): the system Now Playing
/// adapter, the scripted Music/Spotify events, or neither ran. Rides the take's
/// terminal row as `other_audio_media_route`.
package enum MediaRoute: String, Equatable, Sendable {
  case adapter, scripted, none
}

/// Result of one media operation, reported back to the hold off the effect's own
/// queue. `targets` are what the pause recorded: bundle identifiers of players
/// that accepted a scripted `pause`, or `adapter:<bundle>|<identity>` for the
/// source the adapter paused. `adapterFailure` is the bounded class when the
/// adapter was tried and failed; `route` then names what ran instead.
package struct MediaPauseOutcome: Equatable, Sendable {
  package enum Result: Equatable, Sendable {
    case paused(targets: [String])
    case nothingPlaying
    case consentNeeded
    case consentDenied
    case failed
  }

  package var result: Result
  package var route: MediaRoute
  package var adapterFailure: String?

  package init(_ result: Result, route: MediaRoute = .scripted, adapterFailure: String? = nil) {
    self.result = result
    self.route = route
    self.adapterFailure = adapterFailure
  }

  // Case-shaped constructors so a scripted-route outcome reads like the v1 enum.
  package static func paused(targets: [String], route: MediaRoute = .scripted) -> Self {
    Self(.paused(targets: targets), route: route)
  }
  package static var nothingPlaying: Self { Self(.nothingPlaying) }
  package static var consentNeeded: Self { Self(.consentNeeded) }
  package static var consentDenied: Self { Self(.consentDenied) }
  package static var failed: Self { Self(.failed) }
}

package enum MediaResumeOutcome: Equatable, Sendable {
  case resumed
  case nothingToResume
  /// The source we paused is no longer the Now Playing source, so nothing can
  /// be sent to it. Not a success (it may still be paused) and not our failure.
  case sourceChanged
  case failed
}

/// Pause/resume of whatever is playing. Every operation is keyed by the hold
/// that owns it so a late completion can never be attributed to another take.
/// The live conformer is `LiveMediaPlaybackEffects` in DesktopEffects; it owns
/// the two routes (adapter, then scripted), the serial queue, the consent
/// policy and the `ended` set.
@MainActor
package protocol MediaPlaybackControlling: AnyObject {
  /// Enqueue a pause for `holdID`. `completion` is called on the main actor
  /// exactly once, possibly after the hold has already ended.
  func pause(holdID: UUID, completion: @escaping @MainActor (MediaPauseOutcome) -> Void)
  /// Marks `holdID` ended (a queued pause that has not started issues no events)
  /// and enqueues the resume of whatever that hold's pause recorded.
  func resume(holdID: UUID, completion: @escaping @MainActor (MediaResumeOutcome) -> Void)
  /// Resume from a persisted record of a dead process: only these targets, and
  /// only if each is still running and still paused.
  func resumeOrphan(
    holdID: UUID, targets: [String],
    completion: @escaping @MainActor (MediaResumeOutcome) -> Void)
  /// Raise the Automation consent prompt for running scripted targets, off the
  /// main actor, only when the adapter route is unavailable on this Mac. Called
  /// from the Settings picker when `Pause music` is chosen; `completion` reports
  /// whether the adapter answered, for the picker's availability note.
  func preflightConsent(completion: @escaping @MainActor (Bool) -> Void)
}

/// The pair `WisprBootstrapper.init` requires, non-defaulted, like
/// `makeHotkeyEffects` (#2455 C1): a default would let this test-linked module
/// assemble a root that reaches the real desktop.
package struct OtherAudioEffects {
  let volume: any OutputVolumeControlling
  let media: any MediaPlaybackControlling
  package var requestBluetoothFormat: (@Sendable (UInt32, Bool) -> Int32)?
  package var restoreBluetoothRate: (@Sendable (UInt32, Double) -> Int32)?
  package var openBluetoothLink: FastBluetoothOpen?

  package init(
    volume: any OutputVolumeControlling, media: any MediaPlaybackControlling,
    requestBluetoothFormat: (@Sendable (UInt32, Bool) -> Int32)? = nil,
    restoreBluetoothRate: (@Sendable (UInt32, Double) -> Int32)? = nil,
    openBluetoothLink: FastBluetoothOpen? = nil
  ) {
    self.requestBluetoothFormat = requestBluetoothFormat
    self.restoreBluetoothRate = restoreBluetoothRate
    self.openBluetoothLink = openBluetoothLink
    self.volume = volume
    self.media = media
  }
}
