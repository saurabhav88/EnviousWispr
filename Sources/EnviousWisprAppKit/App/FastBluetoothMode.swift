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

  /// Capture closes an enrolled Bluetooth input even when the output no longer
  /// matches. Use the picker's exact pin or resolved Auto input for readiness
  /// advice only. New consent and standby still require a compatible pair.
  var closesSelectedMic: Bool {
    guard let snapshot = devices.snapshot,
      let input = InputSocket.socketDevice(
        preferredInputDeviceIDOverride: settings.preferredInputDeviceIDOverride,
        devices: snapshot.displayDevices, resolvedAutoInputDeviceID: { snapshot.resolvedAutoDeviceID }),
      !input.uid.isEmpty, snapshot.uidIsBluetooth(input.uid) == true
    else { return false }
    return devices.fastBluetoothClosesInput(input.uid)
  }

  /// Settings show the switch when a connected headset offers the mode. A saved choice
  /// stays visible, so that it can always be turned off.
  var isShown: Bool {
    devices.fastBluetoothSupport != .none || !settings.fastBluetoothByDeviceUID.isEmpty
  }

  /// macOS does not allow the mode on the selected headset now.
  var blockedInput: AudioInputDevice? {
    devices.fastBluetoothSupport == .blocked ? selectedInput : nil
  }

  var current: FastBluetoothDevice? {
    guard !devices.fastBluetoothChecking, let device = selectedInput,
      device == devices.fastBluetoothDevice
    else { return nil }
    return FastBluetoothDevice(id: device.uid, name: device.name)
  }

  /// The current headset has no two-way mode. Its connection gets ready only after a dictation.
  var isOrdinary: Bool { current != nil && devices.fastBluetoothKind == .ordinary }

  var status: Status {
    guard !devices.fastBluetoothChecking, devices.snapshot != nil else { return .checking }
    guard let current else { return .unavailable }
    return settings.fastBluetoothByDeviceUID[current.id] == nil ? .available(current) : .enabled
  }

  /// Show the current input once, followed by saved choices that can always
  /// be turned off, even if the headset is no longer connected.
  var choices: [FastBluetoothDevice] {
    let selected = current
    let blocked = blockedInput?.uid
    let others = settings.fastBluetoothByDeviceUID
      .filter { $0.key != selected?.id }
      .map { FastBluetoothDevice(id: $0.key, name: $0.value) }
      .sorted { ($0.id == blocked ? 0 : 1, $0.name, $0.id) < ($1.id == blocked ? 0 : 1, $1.name, $1.id) }
    return (selected.map { [$0] } ?? []) + others
  }

  /// The headset of the main row. nil shows a hint there. The text about a block must not
  /// disappear behind another saved headset.
  var mainChoice: FastBluetoothDevice? {
    guard let blockedInput else { return choices.first }
    return choices.first { $0.id == blockedInput.uid }
  }

  func set(_ enabled: Bool, for device: FastBluetoothDevice) {
    guard !enabled || current == device else { return }
    settings.setFastBluetooth(enabled, for: device.id, name: device.name)
  }
}
