import CoreAudio
import Foundation

/// The only Bluetooth profile write. The audio session owns admission and verification.
package enum LiveHeadsetFormatEffect {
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
