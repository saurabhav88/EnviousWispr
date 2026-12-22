import AVFoundation
import CoreAudio
import Foundation
import os

/// #5416. BluetoothFormatSession owns the pair, consent and profile. Its serial
/// effects queue owns all three calls here, including shutdown after revocation.
package enum LiveBluetoothLink {
  nonisolated package static func open(
    _ input: UInt32, _ uid: String, _ permitted: @escaping @Sendable () -> Bool
  ) throws -> (valid: @Sendable () -> Bool, stop: @Sendable () -> Bool)? {
    guard !Thread.isMainThread else { return nil }
    return try open(input, uid, permitted, using: .live)
  }

  enum Failure: Error { case unverifiedCleanup }

  static func open(
    _ input: UInt32, _ uid: String, _ permitted: @escaping @Sendable () -> Bool, using hal: Driver
  ) throws -> (valid: @Sendable () -> Bool, stop: @Sendable () -> Bool)? {
    guard input != kAudioObjectUnknown, input != kAudioObjectSystemObject,
      uid.hasSuffix(":input"), uid.utf8.count > 6, permitted(), hal.authorized(),
      let stream = hal.inputStream(input, uid)
    else { return nil }

    // Even a disabled stream can present a non-null address. The callback
    // neither inspects its arguments nor has any context to forward them to.
    var created: AudioDeviceIOProcID?
    let status = hal.create(input, { _, _, _, _, _, _, _ in noErr }, &created)
    guard let token = created else {
      // A nil ID passed to Start would run the hardware without an IOProc.
      if status == noErr { throw Failure.unverifiedCleanup }
      return nil
    }

    // One owner for pre-start failures, late revocation and normal shutdown.
    // A second stop must report the first result, even if it was a failure.
    let closed = OSAllocatedUnfairLock<Bool?>(initialState: nil)
    @Sendable func close(startAttempted: Bool) -> Bool {
      let previous = closed.withLock { result in
        let previous = result
        if previous == nil { result = false }  // Claim shutdown before entering HAL.
        return previous
      }
      if let previous { return previous }
      let stopped = !startAttempted || hal.stop(input, token) == noErr
      let destroyed = hal.destroy(input, token) == noErr
      let safe = stopped && destroyed
      closed.withLock { $0 = safe }
      return safe
    }

    @Sendable func valid() -> Bool {
      guard closed.withLock({ $0 == nil }), hal.inputStream(input, uid) == stream,
        hal.disabled(input, token), hal.authorized()
      else { return false }
      return permitted()
    }

    guard status == noErr, permitted(), hal.authorized(),
      hal.inputStream(input, uid) == stream, hal.disable(input, token), valid()
    else {
      guard close(startAttempted: false) else { throw Failure.unverifiedCleanup }
      return nil
    }
    // Start can outlive the intent. Never race it with a separate Stop.
    guard hal.start(input, token) == noErr, valid() else {
      guard close(startAttempted: true) else { throw Failure.unverifiedCleanup }
      return nil
    }
    return (valid, { close(startAttempted: true) })
  }

  struct Driver: Sendable {
    typealias Usage = AudioHardwareIOProcStreamUsage
    typealias Operation = @Sendable (AudioDeviceID, AudioDeviceIOProcID) -> OSStatus

    let authorized: @Sendable () -> Bool
    let defaultInput: @Sendable () -> AudioDeviceID?
    let uid: @Sendable (AudioDeviceID) -> String?
    let streams: @Sendable (AudioDeviceID, AudioObjectPropertyScope) -> [AudioStreamID]?
    let create: @Sendable (AudioDeviceID, AudioDeviceIOProc, inout AudioDeviceIOProcID?) -> OSStatus
    let write: @Sendable (AudioDeviceID, AudioObjectPropertyAddress, Usage) -> OSStatus
    let read:
      @Sendable (AudioDeviceID, AudioObjectPropertyAddress, inout UInt32, inout Usage) -> OSStatus
    let start: Operation
    let stop: Operation
    let destroy: Operation

    // Only the observed one-stream mic endpoint is supported. Its paired
    // speakers are a separate device. The trailing usage array has one slot.
    func inputStream(_ device: AudioDeviceID, _ expected: String) -> AudioStreamID? {
      guard defaultInput() == device, uid(device)?.utf8.elementsEqual(expected.utf8) == true,
        let inputs = streams(device, kAudioObjectPropertyScopeInput), inputs.count == 1,
        let stream = inputs.first, stream != kAudioObjectUnknown,
        streams(device, kAudioObjectPropertyScopeOutput) == []
      else { return nil }
      return stream
    }

    private var usage: AudioObjectPropertyAddress {
      .init(
        mSelector: kAudioDevicePropertyIOProcStreamUsage, mScope: kAudioObjectPropertyScopeInput,
        mElement: kAudioObjectPropertyElementMain)
    }

    func disable(_ input: AudioDeviceID, _ token: AudioDeviceIOProcID) -> Bool {
      let pointer = unsafeBitCast(token, to: UnsafeMutableRawPointer.self)
      let value = Usage(mIOProc: pointer, mNumberStreams: 1, mStreamIsOn: 0)
      return write(input, usage, value) == noErr
    }

    func disabled(_ input: AudioDeviceID, _ token: AudioDeviceIOProcID) -> Bool {
      let pointer = unsafeBitCast(token, to: UnsafeMutableRawPointer.self)
      // The getter requires the ID on input. Seed the flag independently
      // so a successful call that wrote nothing cannot certify the setup.
      var value = Usage(mIOProc: pointer, mNumberStreams: 1, mStreamIsOn: .max)
      var bytes = UInt32(MemoryLayout<Usage>.size)
      return read(input, usage, &bytes, &value) == noErr && bytes == MemoryLayout<Usage>.size
        && value.mIOProc == pointer && value.mNumberStreams == 1 && value.mStreamIsOn == 0
    }

    static let live = Driver(
      authorized: { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized },
      defaultInput: {
        word(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice)
      },
      uid: { device in
        var address = AudioObjectPropertyAddress(
          mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal,
          mElement: kAudioObjectPropertyElementMain)
        var uid: Unmanaged<CFString>?
        let length = UInt32(MemoryLayout.size(ofValue: uid))
        var size = length
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid) == noErr,
          size == length, let uid
        else { return nil }
        let value = uid.takeRetainedValue()
        guard CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
        return value as String
      },
      streams: { device, scope in
        var address = AudioObjectPropertyAddress(
          mSelector: kAudioDevicePropertyStreams, mScope: scope,
          mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr else {
          return nil
        }
        if size == 0 { return [] }
        guard size == MemoryLayout<AudioStreamID>.size,
          let stream = word(device, address.mSelector, scope)
        else { return nil }
        return [stream]
      },
      create: { AudioDeviceCreateIOProcID($0, $1, nil, &$2) },
      write: { device, property, value in
        var address = property
        var writable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(device, &address, &writable) == noErr,
          writable.boolValue
        else { return kAudioHardwareIllegalOperationError }
        var copy = value
        return AudioObjectSetPropertyData(
          device, &address, 0, nil, UInt32(MemoryLayout<Usage>.size), &copy)
      },
      read: { device, property, bytes, value in
        var address = property
        return AudioObjectGetPropertyData(device, &address, 0, nil, &bytes, &value)
      },
      start: { AudioDeviceStart($0, $1) },
      stop: { AudioDeviceStop($0, $1) },
      destroy: { AudioDeviceDestroyIOProcID($0, $1) })

    private static func word(
      _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
      _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> UInt32? {
      var address = AudioObjectPropertyAddress(
        mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
      var value: UInt32 = 0
      var bytes = UInt32(MemoryLayout<UInt32>.size)
      guard AudioObjectGetPropertyData(object, &address, 0, nil, &bytes, &value) == noErr,
        bytes == MemoryLayout<UInt32>.size
      else { return nil }
      return value
    }
  }
}
