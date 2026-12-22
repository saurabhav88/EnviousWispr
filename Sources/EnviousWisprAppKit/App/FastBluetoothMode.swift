import EnviousWisprAudio
import EnviousWisprServices

/// The offer and the settings switch share one consent check. Only the display
/// name crosses the overlay boundary. The presenter keeps the exact input UID.
struct FastBluetoothDevice: Identifiable, Equatable {
  let id: String
  let name: String
}

@MainActor
struct FastBluetoothMode {
  let settings: SettingsManager
  let devices: AudioDeviceList

  enum Status: Equatable {
    case checking
    case unavailable
    case enabled
    case available(FastBluetoothDevice)

    var offer: FastBluetoothDevice? {
      if case .available(let device) = self { return device }
      return nil
    }
  }

  /// Shared by discovery, consent and the final check after permission returns.
  var selectedInput: AudioInputDevice? {
    guard let snapshot = devices.snapshot, snapshot.provesAbsence,
      let uid = snapshot.defaultInputDeviceUID, !uid.isEmpty,
      snapshot.uidIsBluetooth(uid) == true
    else { return nil }
    let matches = snapshot.displayDevices.filter { $0.uid == uid }
    guard matches.count == 1, let device = matches.first, !device.name.isEmpty,
      device.id != 0, device.inputChannelCount == 1
    else { return nil }
    let pin = settings.preferredInputDeviceIDOverride
    guard pin.isEmpty ? snapshot.resolvedAutoDeviceID == device.id : pin == uid else { return nil }
    return device
  }

  var current: FastBluetoothDevice? {
    guard !devices.fastBluetoothChecking, let device = selectedInput,
      device == devices.fastBluetoothDevice
    else { return nil }
    return FastBluetoothDevice(id: device.uid, name: device.name)
  }

  var status: Status {
    guard !devices.fastBluetoothChecking, devices.snapshot != nil else { return .checking }
    guard let current else { return .unavailable }
    return settings.fastBluetoothByDeviceUID[current.id] == nil ? .available(current) : .enabled
  }

  /// Show the current input once, followed by saved choices that can always
  /// be turned off, even if the headset is no longer connected.
  var choices: [FastBluetoothDevice] {
    let selected = current
    let others = settings.fastBluetoothByDeviceUID
      .filter { $0.key != selected?.id }
      .map { FastBluetoothDevice(id: $0.key, name: $0.value) }
      .sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    return (selected.map { [$0] } ?? []) + others
  }

  func set(_ enabled: Bool, for device: FastBluetoothDevice) {
    guard !enabled || current == device else { return }
    settings.setFastBluetooth(enabled, for: device.id, name: device.name)
  }
}
