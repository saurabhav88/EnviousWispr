import AudioToolbox
import CoreAudio
import EnviousWisprAppKit
import Foundation
import os

/// #1413 — the live CoreAudio OUTPUT-scope reads and writes behind
/// `OutputVolumeControlling`. Lives here, not in Audio or AppKit, for the same
/// reason the hotkey and panel effects do: the unit-test target links those
/// modules, and a suite must never lower the developer's speakers
/// (`scripts/check-dependency-direction.sh` bans `AudioObjectSetPropertyData`
/// outside this module).
///
/// Volume is `kAudioHardwareServiceDeviceProperty_VirtualMainVolume` (the value
/// the volume keys move) and mute is `kAudioDevicePropertyMute`, both on the
/// output scope, main element. Existence and settability are asked with
/// `AudioObjectHasProperty` / `AudioObjectIsPropertySettable`; a device that
/// answers no is `.unsupported`, a read that fails is `.unreadable`, and neither
/// ever becomes a fabricated value (plan §3.2).
@MainActor
package final class LiveOutputVolumeEffects: ManagedOutputObserving {
  private let restoreQueue = DispatchQueue(
    label: "com.enviouswispr.output-restore", qos: .userInitiated)
  // A route read for a new chime must never queue behind a stalled speaker
  // restore (or strand the restore behind it). Replies preserve cue order.
  private let cueRouteQueue = DispatchQueue(
    label: "com.enviouswispr.cue-route", qos: .userInitiated)
  private let performRestore: @Sendable (OutputRestoreRequest) -> OutputRestoreResult

  package init() {
    self.performRestore = Self.performOnHardware
  }

  package init(performRestore: @escaping @Sendable (OutputRestoreRequest) -> OutputRestoreResult) {
    self.performRestore = performRestore
  }

  package func restore(
    _ request: OutputRestoreRequest,
    completion: @escaping @MainActor @Sendable (OutputRestoreResult) -> Void
  ) {
    let perform = performRestore
    restoreQueue.async {
      let result = perform(request)
      DispatchQueue.main.async {
        completion(result)
      }
    }
  }

  package func readCueOutput(_ reply: @escaping @MainActor @Sendable (String?) -> Void) {
    cueRouteQueue.async {
      let uid = Self.defaultOutput().flatMap { device -> String? in
        let current = Self.uid(of: device)
        return Self.defaultOutput() == device ? current : nil
      }
      DispatchQueue.main.async { reply(uid) }
    }
  }

  package func observeSharedControls(of device: OutputDeviceIdentity) async -> OutputControlWitness? {
    await withCheckedContinuation { done in
      restoreQueue.async {
        guard let observation = OutputControlObservation(device: device.id),
          Self.defaultOutput() == device.id, Self.controlLayout(of: device.id) == .shared,
          Self.uid(of: device.id) == device.uid, observation.isCurrent
        else {
          done.resume(returning: nil)
          return
        }
        done.resume(returning: OutputControlWitness(device: device) { observation.isCurrent })
      }
    }
  }

  package func identity(of device: AudioDeviceID) -> OutputDeviceIdentity? {
    guard let uid = Self.uid(of: device) else { return nil }
    return OutputDeviceIdentity(id: device, uid: uid, transportTypeRaw: Self.transportType(of: device))
  }

  /// Every device on the system, input-only and output-only alike.
  ///
  /// The size query and the read are two calls, so the list can change between
  /// them (cloud review, PR #3000): a shrunken list leaves a zero-filled tail,
  /// a grown one can leave the held output past the buffer. Only the bytes
  /// CoreAudio wrote back are read, and a failed read or a miss is retried
  /// (three attempts in all) before the device is reported gone, because a
  /// `nil` here retires the hold as `skippedDeviceGone` and leaves the Mac
  /// lowered or muted.
  package func device(forUID uid: String) -> AudioDeviceID? {
    Self.findDevice(forUID: uid)
  }

  package func readVolume(of device: AudioDeviceID) -> OutputPropertyRead<Float> {
    var address = Self.volumeAddress
    switch Self.settability(device, &address) {
    case .supported: break
    case .unsupported: return .unsupported
    case .unreadable: return .unreadable
    }
    return Self.rawReadVolume(of: device)
  }

  package func readWrittenVolume(of device: AudioDeviceID) -> OutputPropertyRead<Float> {
    Self.rawReadVolume(of: device)
  }

  package func readMute(of device: AudioDeviceID) -> OutputPropertyRead<Bool> {
    var address = Self.muteAddress
    switch Self.settability(device, &address) {
    case .supported: break
    case .unsupported: return .unsupported
    case .unreadable: return .unreadable
    }
    return Self.rawReadMute(of: device)
  }

  package func setVolume(_ volume: Float, of device: AudioDeviceID) -> Bool {
    setVolume(volume, of: device, witness: nil)
  }

  package func setMute(_ muted: Bool, of device: AudioDeviceID) -> Bool {
    setMute(muted, of: device, witness: nil)
  }

  package func setVolume(
    _ volume: Float, of device: AudioDeviceID, witness: OutputControlWitness?
  ) -> Bool {
    var address = Self.volumeAddress
    guard Self.isSettable(device, &address), witness?.isCurrent() != false else { return false }
    return Self.writeVolume(volume, of: device)
  }

  package func setMute(
    _ muted: Bool, of device: AudioDeviceID, witness: OutputControlWitness?
  ) -> Bool {
    var address = Self.muteAddress
    guard Self.isSettable(device, &address), witness?.isCurrent() != false else { return false }
    return Self.writeMute(muted, of: device)
  }

  // MARK: - Nonisolated HAL primitives & off-main worker

  nonisolated private static func performOnHardware(
    _ request: OutputRestoreRequest
  ) -> OutputRestoreResult {
    var observation: OutputControlObservation?
    return request.perform(
      deviceForUID: { uid in
        guard let device = findDevice(forUID: uid) else { return nil }
        if request.original.layout != nil {
          observation = OutputControlObservation(device: device)
          guard observation != nil else { return nil }
        }
        return device
      },
      currentUID: uid(of:),
      prepareVolume: prepareVolume(of:),
      prepareMute: prepareMute(of:),
      readVolume: rawReadVolume(of:),
      readMute: rawReadMute(of:),
      setVolume: { observation?.isCurrent != false && writeVolume($0, of: $1) },
      setMute: { observation?.isCurrent != false && writeMute($0, of: $1) },
      controlLayout: {
        let layout = controlLayout(of: $0)
        return observation?.isCurrent == false ? .unknown : layout
      })
  }

  nonisolated private static func defaultOutput() -> AudioDeviceID? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var current: AudioDeviceID = 0
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let status = AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &current)
    return status == noErr && size == MemoryLayout<AudioDeviceID>.size && current != 0 ? current : nil
  }

  /// nil denotes an ordinary output, .unknown a moving or incomplete set of
  /// headset controls. Runs only on the worker, never in a main-actor setter.
  nonisolated private static func controlLayout(of device: AudioDeviceID) -> OutputControlLayout? {
    func global(_ selector: UInt32) -> UInt32? {
      var address = AudioObjectPropertyAddress(
        mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
      var value: UInt32 = 0
      var size = UInt32(MemoryLayout<UInt32>.size)
      guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr,
        size == MemoryLayout<UInt32>.size else { return nil }
      return value
    }
    func hasVolume(_ element: UInt32) -> Bool {
      var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeOutput,
        mElement: element)
      return AudioObjectHasProperty(device, &address)
    }
    guard let transport = transportType(of: device) else { return .unknown }
    guard transport == kAudioDeviceTransportTypeBluetooth else { return nil }
    // A legacy orphan on ordinary Bluetooth keeps its existing behavior.
    // A read failure on an advertised stereo capability is inconclusive.
    for selector: UInt32 in [0x73687370, 0x7368616C] {  // shsp, shal
      var address = AudioObjectPropertyAddress(
        mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
      guard AudioObjectHasProperty(device, &address) else { return nil }
      guard let value = global(selector), value <= 1 else { return .unknown }
      guard value == 1 else { return nil }
    }
    let profile = global(OutputControlObservation.profile)
    let shared = hasVolume(0), left = hasVolume(1), right = hasVolume(2)
    guard let profile, global(OutputControlObservation.profile) == profile else { return .unknown }
    switch (profile, shared, left, right) {
    case (0x7473636F, true, false, false): return .shared  // tsco
    case (0x7461636C, false, true, true): return .channels  // tacl
    default: return .unknown
    }
  }

  nonisolated private static func findDevice(forUID uid: String) -> AudioDeviceID? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDevices,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    let system = AudioObjectID(kAudioObjectSystemObject)
    let stride = MemoryLayout<AudioDeviceID>.size
    for _ in 0..<3 {
      var size: UInt32 = 0
      guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr
      else { continue }
      let count = Int(size) / stride
      guard count > 0 else { continue }
      var ids = [AudioDeviceID](repeating: 0, count: count)
      size = UInt32(count * stride)
      guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr
      else { continue }
      if let device = ids.prefix(Int(size) / stride).first(where: { Self.uid(of: $0) == uid }) {
        return device
      }
    }
    return nil
  }

  nonisolated private static func prepareVolume(of device: AudioDeviceID) -> Bool {
    var address = volumeAddress
    return isSettable(device, &address)
  }

  nonisolated private static func prepareMute(of device: AudioDeviceID) -> Bool {
    var address = muteAddress
    return isSettable(device, &address)
  }

  nonisolated private static func rawReadVolume(of device: AudioDeviceID) -> OutputPropertyRead<Float>
  {
    var address = volumeAddress
    var value: Float32 = 0
    var size = UInt32(MemoryLayout<Float32>.size)
    let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value)
    return status == noErr && size == MemoryLayout<Float32>.size && (0...1).contains(value)
      ? .value(value) : .unreadable
  }

  nonisolated private static func rawReadMute(of device: AudioDeviceID) -> OutputPropertyRead<Bool> {
    var address = muteAddress
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value)
    return status == noErr && size == MemoryLayout<UInt32>.size && value <= 1
      ? .value(value != 0) : .unreadable
  }

  nonisolated private static func writeVolume(_ volume: Float, of device: AudioDeviceID) -> Bool {
    var address = volumeAddress
    var value = Float32(min(max(volume, 0), 1))
    let size = UInt32(MemoryLayout<Float32>.size)
    return AudioObjectSetPropertyData(device, &address, 0, nil, size, &value) == noErr
  }

  nonisolated private static func writeMute(_ muted: Bool, of device: AudioDeviceID) -> Bool {
    var address = muteAddress
    var value: UInt32 = muted ? 1 : 0
    let size = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectSetPropertyData(device, &address, 0, nil, size, &value) == noErr
  }

  // MARK: - Addresses and probes

  nonisolated private static var volumeAddress: AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
      mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
      mScope: kAudioObjectPropertyScopeOutput,
      mElement: kAudioObjectPropertyElementMain)
  }

  nonisolated private static var muteAddress: AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyMute,
      mScope: kAudioObjectPropertyScopeOutput,
      mElement: kAudioObjectPropertyElementMain)
  }

  private enum Settability { case supported, unsupported, unreadable }

  /// Existence AND settability; the settable query returns a status and a
  /// Boolean. A failed QUERY is `unreadable`, not `unsupported`: it proves
  /// nothing about the device.
  nonisolated private static func settability(
    _ device: AudioDeviceID, _ address: inout AudioObjectPropertyAddress
  ) -> Settability {
    guard AudioObjectHasProperty(device, &address) else { return .unsupported }
    var settable: DarwinBoolean = false
    guard AudioObjectIsPropertySettable(device, &address, &settable) == noErr else {
      return .unreadable
    }
    return settable.boolValue ? .supported : .unsupported
  }

  nonisolated private static func isSettable(
    _ device: AudioDeviceID, _ address: inout AudioObjectPropertyAddress
  ) -> Bool {
    if case .supported = settability(device, &address) { return true }
    return false
  }

  nonisolated private static func transportType(of device: AudioDeviceID) -> UInt32? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyTransportType,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr,
      size == MemoryLayout<UInt32>.size else { return nil }
    return value
  }

  nonisolated private static func uid(of device: AudioDeviceID) -> String? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyDeviceUID,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr,
      let value
    else { return nil }
    let uid = value.takeRetainedValue() as String
    return size == MemoryLayout<Unmanaged<CFString>?>.size && !uid.isEmpty ? uid : nil
  }
}

/// Just the invalidation latch crosses threads. Registration tuples are built
/// on one worker and handed off intact for removal after the last use. The
/// callbacks retain only the latch, never the observation or the hold.
private final class OutputControlObservation: Sendable {
  static let profile: UInt32 = 0x61766370  // avcp

  private typealias Listener =
    @convention(block) @Sendable (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void
  private struct Registration: Sendable {
    let object: AudioObjectID
    let address: AudioObjectPropertyAddress
    let block: Listener
  }
  private let registrations: [Registration]
  private let invalid = OSAllocatedUnfairLock(initialState: false)
  var isCurrent: Bool { invalid.withLock { !$0 } }

  init?(device: AudioDeviceID) {
    let system = AudioObjectID(kAudioObjectSystemObject)
    let latch = invalid
    let block: Listener = { _, _ in latch.withLock { $0 = true } }
    var installed: [Registration] = []
    for (object, selector) in [
      (device, Self.profile), (device, kAudioObjectPropertyControlList),
      (device, kAudioDevicePropertyDeviceUID), (system, kAudioHardwarePropertyDevices),
      (system, kAudioHardwarePropertyDefaultOutputDevice), (system, kAudioHardwarePropertyServiceRestarted),
    ] {
      var address = AudioObjectPropertyAddress(
        mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
      guard AudioObjectAddPropertyListenerBlock(object, &address, nil, block) == noErr else {
        Self.remove(installed)
        return nil
      }
      installed.append(Registration(object: object, address: address, block: block))
    }
    registrations = installed
  }

  deinit {
    DispatchQueue.global(qos: .userInitiated).async { [registrations] in
      Self.remove(registrations)
    }
  }

  private static func remove(_ registrations: [Registration]) {
    for item in registrations {
      var address = item.address
      AudioObjectRemovePropertyListenerBlock(item.object, &address, nil, item.block)
    }
  }
}
