import CoreAudio
import Foundation
import os

// #1413 — the seams `OtherAudioHold` drives. The LIVE implementations (CoreAudio
// output writes, Apple events to Music/Spotify) live in `EnviousWisprDesktopEffects`
// and are chosen in `LiveApplication`; this module and the unit-test target only
// ever see these protocols, for the same reason `DesktopHotkeyEffects` exists:
// a suite must never lower the developer's speakers or pause their Spotify.

/// The original values of the default output device, captured before any write.
/// `nil` means the device exposes no such (settable) property, which is a fact
/// about the device, not a read failure.
package struct OutputVolumeSnapshot: Codable, Equatable, Sendable {
  package var deviceUID: String
  package var volume: Float?
  package var muted: Bool?
  package init(deviceUID: String, volume: Float? = nil, muted: Bool? = nil) {
    self.deviceUID = deviceUID
    self.volume = volume
    self.muted = muted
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
  /// #4971: Off-main conditional restore transaction (`reading` -> `writing`/`abandoned`).
  func restore(
    _ request: OutputRestoreRequest,
    completion: @escaping @MainActor @Sendable (OutputRestoreResult) -> Void
  )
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
    setMute: (Bool, AudioDeviceID) -> Bool
  ) -> OutputRestoreResult {
    let volumeActive = isOrphan ? volume.blocksRetirement : volume == .applied
    let muteActive = isOrphan ? mute.blocksRetirement : mute == .applied

    var outVolume = (!isOrphan && volume == .appliedUnconfirmed) ? .unresolved : volume
    var outMute = (!isOrphan && mute == .appliedUnconfirmed) ? .unresolved : mute

    guard volumeActive || muteActive else {
      return OutputRestoreResult(
        volume: outVolume, mute: outMute, foundDevice: true,
        wasAbandoned: phase.wasAbandoned,
        confirmedRestored: !phase.wasAbandoned && outVolume != .unresolved && outMute != .unresolved)
    }

    guard let device = deviceForUID(original.deviceUID) else {
      return OutputRestoreResult(
        volume: volumeActive ? .skippedDeviceGone : outVolume,
        mute: muteActive ? .skippedDeviceGone : outMute,
        foundDevice: false,
        wasAbandoned: phase.wasAbandoned,
        confirmedRestored: false)
    }

    var pendingVolume: Float?
    var pendingMute: Bool?
    var uidMismatch = false

    if volumeActive {
      if let targetVolume = original.volume, prepareVolume(device) {
        if let actualUID = currentUID(device) {
          if actualUID == original.deviceUID {
            switch readVolume(device) {
            case .value(let current):
              let reference: Float? =
                if !isOrphan {
                  volume == .applied ? appliedVolume : nil
                } else {
                  volume == .applied ? appliedVolume : intendedVolume
                }
              if let reference {
                if abs(current - reference) <= tolerance {
                  pendingVolume = targetVolume
                } else {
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
              let reference: Bool? =
                if !isOrphan {
                  mute == .applied ? appliedMute : nil
                } else {
                  mute == .applied ? appliedMute : intendedMute
                }
              if let reference {
                if current == reference {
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

    let abandonedBeforeWrite = phase.wasAbandoned
    if abandonedBeforeWrite {
      return OutputRestoreResult(
        volume: volume, mute: mute, foundDevice: !uidMismatch,
        wasAbandoned: true, confirmedRestored: false)
    }

    guard pendingVolume != nil || pendingMute != nil else {
      let noUnresolved =
        outVolume != .unresolved && outMute != .unresolved
        && (!volumeActive || outVolume == .skippedUserChanged || outVolume == .skippedDeviceGone)
        && (!muteActive || outMute == .skippedUserChanged || outMute == .skippedDeviceGone)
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
        if case .value(let readBack) = readVolume(device), abs(readBack - targetVolume) <= tolerance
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
        if case .value(let readBack) = readMute(device), readBack == targetMute {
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
  package init(volume: any OutputVolumeControlling, media: any MediaPlaybackControlling) {
    self.volume = volume
    self.media = media
  }
}
