import AppKit
import CoreAudio
import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprAudio
@testable import EnviousWisprServices

@MainActor
@Suite(.tags(.productOutcome))
struct FastBluetoothCoordinatorTests {
  private typealias Inventory = AudioDeviceListSnapshotTests

  @MainActor
  private final class Rig {
    let workspace = NotificationCenter()
    let lock = NotificationCenter()
    let settings = SettingsManager(defaults: TestDefaults.suite("fast-bt-\(UUID())")!)
    let audio = AudioCaptureManager()
    let inventory: Inventory.Rig
    var events: Inventory.Events { inventory.events }
    var age: Double? = 0
    var allowed = true
    var pausePermission = false
    lazy var coordinator = makeCoordinator()

    private func makeCoordinator() -> FastBluetoothCoordinator {
      FastBluetoothCoordinator(
        mode: .init(settings: settings, devices: inventory.list), audio: audio,
        check: { _ in true },
        authorized: { [unowned self] in
          events.send("permission")
          if pausePermission { return await events.next("answer") }
          return allowed
        }, idleSeconds: { [unowned self] in age },
        update: { [unowned self] input, prepare in
          events.send(input == nil ? "release" : (prepare ? "prepare" : "keep"))
        },
        refreshCard: { [unowned self] in events.send("card") })
    }

    init(enrolled: Bool = true, complete: Bool = true) {
      let mic = AudioDeviceSnapshot.Device(
        id: 7, name: "Air", uid: "pair", inputChannelCount: 1,
        rawTransport: kAudioDeviceTransportTypeBluetooth)
      let snapshot = AudioDeviceSnapshot(
        listReadSucceeded: true, devices: [mic], channelsComplete: complete,
        identitiesComplete: true, resolvedAutoDeviceID: 7, defaultDeviceID: 7,
        defaultDeviceTransport: mic.rawTransport, defaultInputDeviceUID: "pair")
      inventory = Inventory.Rig([.init(snapshot: snapshot, gated: false)])
      settings.onboardingState = .completed
      if enrolled { settings.setFastBluetooth(true, for: "pair", name: "Air") }
    }

    func start() async throws {
      inventory.list.requestRefresh()
      try #require(await events.next("applied"))
      coordinator.start(workspace: workspace, distributed: lock)
    }

    func finish() {
      coordinator.stop()
      inventory.finish()
    }
  }

  @Test("Discovering a supported input is not consent and never opens a mic")
  func explicitConsent() async throws {
    let rig = Rig(enrolled: false)
    defer { rig.finish() }
    try await rig.start()
    try #require(await rig.events.next("card"))
    #expect(!rig.events.all.contains("permission"))
    #expect(rig.audio.fastBluetoothInputUIDs.isEmpty)
    rig.settings.setFastBluetooth(true, for: "pair", name: "Air")
    rig.coordinator.settingsChanged(.fastBluetoothByDeviceUID)
    try #require(await rig.events.next("prepare"))
    #expect(rig.audio.fastBluetoothInputUIDs == ["pair"])
    rig.settings.setFastBluetooth(false, for: "pair", name: "Air")
    rig.coordinator.settingsChanged(.fastBluetoothByDeviceUID)
    #expect(rig.events.all.last == "release")
    #expect(rig.audio.fastBluetoothInputUIDs.isEmpty)
  }

  @Test("Only recent activity can open a connection and ten idle minutes end it")
  func activity() async throws {
    let rig = Rig()
    defer { rig.finish() }
    rig.age = 30
    try await rig.start()
    try #require(await rig.events.next("card"))
    #expect(!rig.events.all.contains("permission"))
    rig.age = 29.99
    rig.coordinator.devicesChanged()
    try #require(await rig.events.next("prepare"))
    rig.age = 599
    rig.coordinator.devicesChanged()
    try #require(await rig.events.next("keep"))
    rig.age = 600
    rig.coordinator.devicesChanged()
    try #require(await rig.events.next("release"))
    #expect(rig.events.all.filter { $0 == "prepare" }.count == 1)
  }

  @Test("Unlock alone cannot resume a sleeping Mac or restore a missing pin")
  func sleepAndLock() async throws {
    let rig = Rig()
    defer { rig.finish() }
    try await rig.start()
    try #require(await rig.events.next("prepare"))
    rig.lock.post(name: .init("com.apple.screenIsLocked"), object: nil)
    #expect(rig.events.all.last == "release")
    rig.workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
    rig.lock.post(name: .init("com.apple.screenIsUnlocked"), object: nil)
    #expect(rig.inventory.list.fastBluetoothDevice == nil)
    #expect(!rig.inventory.list.fastBluetoothChecking)
    rig.workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
    try #require(await rig.events.next("prepare", occurrence: 2))
    rig.settings.preferredInputDeviceIDOverride = "gone"
    rig.coordinator.settingsChanged(.preferredInputDeviceIDOverride)
    #expect(rig.events.all.last == "release")
    #expect(rig.inventory.list.fastBluetoothDevice == nil)
  }

  @Test("A partial list cannot offer or prepare a headset")
  func incompleteList() async throws {
    let rig = Rig(complete: false)
    defer { rig.finish() }
    try await rig.start()
    #expect(!rig.inventory.list.fastBluetoothChecking)
    #expect(rig.inventory.list.fastBluetoothDevice == nil)
    #expect(!rig.events.all.contains("permission"))
  }

  @Test("Losing permission releases a connection and a late answer cannot replace it")
  func revoke() async throws {
    let rig = Rig()
    defer { rig.finish() }
    try await rig.start()
    try #require(await rig.events.next("prepare"))
    rig.allowed = false
    rig.coordinator.devicesChanged()
    try #require(await rig.events.next("release"))
    rig.pausePermission = true
    rig.coordinator.devicesChanged()
    try #require(await rig.events.next("permission", occurrence: 3))
    rig.coordinator.stop()
    rig.events.send("answer")
    #expect(rig.events.all.filter { $0 == "prepare" }.count == 1)
  }

  #if DEBUG
    @Test(
      "Only the enrolled Bluetooth bind releases its live mic under Always",
      arguments: ["enrolled", "other", "built-in", "unknown", "mid-idle"])
    func actualBind(_ situation: String) {
      let audio = AudioCaptureManager()
      audio.warmEnginePolicy = .always
      let source = HALDeviceInputSource()
      source.setBoundInputDeviceForTesting(
        BoundInputDevice(
          deviceID: 7, deviceUID: situation == "unknown" ? nil : "pair",
          transportLabel: situation == "built-in" ? "built_in" : "bluetooth",
          resolutionSource: "system_default", inputChannel: 0))
      audio.installCapturedSourceForTesting(source, sessionID: 1)
      if situation != "mid-idle" {
        audio.fastBluetoothInputUIDs = [situation == "other" ? "different" : "pair"]
      }
      audio.releaseUnstartedCapture()
      if situation == "mid-idle" {
        #expect(audio.hasActiveSourceForTesting)
        audio.fastBluetoothInputUIDs = ["pair"]
      }
      #expect(audio.hasActiveSourceForTesting == !["enrolled", "mid-idle"].contains(situation))
      #expect(audio.warmEnginePolicy == .always)
    }
  #endif
}
