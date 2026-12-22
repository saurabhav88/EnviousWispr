import CoreAudio
import Foundation

/// The only Bluetooth profile writes. The audio session owns admission and verification.
package enum LiveHeadsetFormatEffect {
  /// #5416. An ordinary headset has no format to leave. Its music rate on the output ends the
  /// call mode about two seconds before macOS does.
  nonisolated package static func restore(_ output: UInt32, _ musicHz: Double) -> Int32 {
    guard !Thread.isMainThread, output != kAudioObjectUnknown, musicHz >= 44_100 else {
      return kAudioHardwareIllegalOperationError
    }
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyNominalSampleRate,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var rate = musicHz
    return AudioObjectSetPropertyData(
      output, &address, 0, nil, UInt32(MemoryLayout<Double>.size), &rate)
  }

  nonisolated package static func request(_ output: UInt32, _ enter: Bool) -> Int32 {
    guard !Thread.isMainThread, output != kAudioObjectUnknown else {
      return kAudioHardwareIllegalOperationError
    }
    var address = AudioObjectPropertyAddress(
      mSelector: 0x6274_666F,  // btfo
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    let value: UInt32 = enter ? 1 : 0
    let payload = ["kBluetoothAudioDevicePropertyFormat": NSNumber(value: value)] as CFDictionary
    var reference = Unmanaged.passUnretained(payload)
    let bytes = UInt32(MemoryLayout.size(ofValue: reference))
    return withExtendedLifetime(payload) {
      withUnsafePointer(to: &reference) {
        AudioObjectSetPropertyData(output, &address, 0, nil, bytes, $0)
      }
    }
  }
}
