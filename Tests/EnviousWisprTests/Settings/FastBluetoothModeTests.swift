import CoreAudio
import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprAudio
@testable import EnviousWisprServices

/// #5416: consent and revocation must refer to the exact headset shown to the
/// user. All device reads come from the snapshot fixture, including output.
@MainActor
@Suite(.tags(.productOutcome))
struct FastBluetoothModeTests {
  private func snapshot(auto: AudioDeviceID = 1) -> AudioDeviceSnapshot {
    let devices: [AudioDeviceSnapshot.Device] = [1, 2].map { id in
      .init(
        id: id, name: "Headset \(id)", uid: "uid-\(id)", inputChannelCount: 1,
        rawTransport: kAudioDeviceTransportTypeBluetooth)
    }
    return AudioDeviceSnapshot(
      listReadSucceeded: true, devices: devices, channelsComplete: true, identitiesComplete: true,
      resolvedAutoDeviceID: auto, defaultDeviceID: 1,
      defaultDeviceTransport: kAudioDeviceTransportTypeBluetooth, defaultInputDeviceUID: "uid-1")
  }

  @Test("Auto, explicit selection and the verified default must agree at the click")
  func verifyAgainAtConsent() async throws {
    let snapshot = snapshot(auto: 2)
    let rig = AudioDeviceListSnapshotTests.Rig([.init(snapshot: snapshot, gated: false)])
    defer { rig.finish() }
    let settings = SettingsManager(defaults: TestDefaults.suite("fast-\(UUID())")!)
    let mode = FastBluetoothMode(settings: settings, devices: rig.list)
    rig.list.fastBluetoothDevice = snapshot.displayDevices[0]
    rig.list.requestRefresh()
    try #require(await rig.events.next("applied"))
    settings.selectedInputDeviceUID = "uid-1"
    #expect(mode.current == nil)
    settings.preferredInputDeviceIDOverride = "uid-1"
    let one = try #require(mode.current)
    settings.preferredInputDeviceIDOverride = "missing"
    mode.set(true, for: one)
    settings.preferredInputDeviceIDOverride = "uid-2"
    rig.list.fastBluetoothDevice = snapshot.displayDevices[1]
    #expect(mode.current == nil)
    #expect(settings.fastBluetoothByDeviceUID.isEmpty)
    settings.preferredInputDeviceIDOverride = "uid-1"
    rig.list.fastBluetoothDevice = snapshot.displayDevices[0]
    rig.list.fastBluetoothChecking = true
    mode.set(true, for: one)
    #expect(settings.fastBluetoothByDeviceUID.isEmpty)
    rig.list.fastBluetoothChecking = false
    mode.set(true, for: one)
    #expect(settings.fastBluetoothByDeviceUID == ["uid-1": "Headset 1"])
  }

  @Test("Always still closes the enrolled input when output moves to Mac speakers")
  func readinessFollowsCaptureWithoutMatchingOutput() async throws {
    let snapshot = snapshot()
    let rig = AudioDeviceListSnapshotTests.Rig([.init(snapshot: snapshot, gated: false)])
    defer { rig.finish() }
    let settings = SettingsManager(defaults: TestDefaults.suite("fast-\(UUID())")!)
    settings.onboardingState = .completed
    settings.warmEnginePolicy = .always
    settings.setFastBluetooth(true, for: "uid-1", name: "Headset 1")
    let mode = FastBluetoothMode(settings: settings, devices: rig.list)
    rig.list.requestRefresh()
    try #require(await rig.events.next("applied"))
    // No coordinator on an unsupported system, so readiness stays as it is.
    #expect(!mode.closesSelectedMic)

    let audio = AudioCaptureManager()
    audio.lane = AudioUnitLane(label: "test.fast-mode")
    let coordinator = FastBluetoothCoordinator(
      mode: mode, audio: audio, check: { _ in .init(support: .connected) },
      authorized: { false }, idleSeconds: { nil },
      update: { _, _ in Issue.record("No standby on a mismatched output") },
      refreshCard: { rig.events.send("checked") })
    coordinator.start(workspace: NotificationCenter(), distributed: NotificationCenter())
    defer { coordinator.stop() }
    try #require(await rig.events.next("checked"))
    #expect(mode.status == .unavailable && mode.current == nil)
    #expect(mode.closesSelectedMic && mode.isShown)
    settings.preferredInputDeviceIDOverride = "uid-2"
    #expect(!mode.closesSelectedMic)
    settings.preferredInputDeviceIDOverride = "uid-1"
    #expect(mode.closesSelectedMic)
    settings.setFastBluetooth(false, for: "uid-1", name: "Headset 1")
    coordinator.settingsChanged(.fastBluetoothByDeviceUID)
    #expect(!mode.closesSelectedMic && mode.isShown && settings.warmEnginePolicy == .always)
  }

  @Test("A verified Auto input is saved once and can be turned off while disconnected")
  func saveAndRevoke() async throws {
    let snapshot = snapshot()
    let rig = AudioDeviceListSnapshotTests.Rig([.init(snapshot: snapshot, gated: false)])
    defer { rig.finish() }
    let defaults = TestDefaults.suite("fast-\(UUID())")!
    defaults.set(["uid-1": 1], forKey: "fastBluetoothByDeviceUID")
    let settings = SettingsManager(defaults: defaults)
    let mode = FastBluetoothMode(settings: settings, devices: rig.list)
    #expect(settings.fastBluetoothByDeviceUID.isEmpty)
    #expect(SettingsManager.unifiedDefaultsKeys.filter { $0 == "fastBluetoothByDeviceUID" }.count == 1)
    rig.list.fastBluetoothDevice = snapshot.displayDevices[0]
    #expect(mode.status == .checking && mode.choices.isEmpty)
    rig.list.requestRefresh()
    try #require(await rig.events.next("applied"))
    let one = try #require(mode.status.offer)
    var changes: [SettingsManager.SettingKey] = []
    settings.onChange = { changes.append($0) }
    mode.set(true, for: one)
    mode.set(true, for: one)
    #expect(changes == [.fastBluetoothByDeviceUID])
    #expect(mode.status == .enabled && mode.choices == [one])
    settings.setFastBluetooth(true, for: "other", name: "Second")
    rig.list.fastBluetoothDevice = nil
    let reloaded = SettingsManager(defaults: defaults)
    let saved = FastBluetoothMode(settings: reloaded, devices: rig.list)
    #expect(saved.choices.first == one && saved.choices.count == 2)
    saved.set(false, for: one)
    saved.set(true, for: one)
    #expect(SettingsManager(defaults: defaults).fastBluetoothByDeviceUID == ["other": "Second"])
  }
}
