import AppKit
import CoreAudio
import EnviousWisprCore
import Foundation
import Testing
import os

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
    let recheck: Duration
    let settle: Duration
    let answer = OSAllocatedUnfairLock(
      initialState: FastBluetoothCapability(support: .ready, model: "2027"))
    lazy var coordinator = makeCoordinator()

    private func makeCoordinator() -> FastBluetoothCoordinator {
      FastBluetoothCoordinator(
        mode: .init(settings: settings, devices: inventory.list), audio: audio,
        check: { [answer] _ in answer.withLock { $0 } }, recheck: recheck, settle: settle,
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

    init(enrolled: Bool = true, complete: Bool = true, recheck: Duration = .seconds(10), settle: Duration? = nil) {
      self.recheck = recheck
      self.settle = settle ?? recheck
      audio.lane = AudioUnitLane(label: "test.fast-bt")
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

  @Test("A capable headset that is not selected shows the switch and prepares nothing")
  func listeningOnly() async throws {
    let rig = Rig(enrolled: false)
    defer { rig.finish() }
    let mode = FastBluetoothMode(settings: rig.settings, devices: rig.inventory.list)
    rig.answer.withLock { $0.support = .connected }
    try await rig.start()
    #expect(!mode.isShown)
    try #require(await rig.events.next("card"))
    #expect(mode.isShown && mode.choices.isEmpty && mode.status == .unavailable)
    #expect(!rig.events.all.contains("permission"))
    #expect(rig.coordinator.facts(.init(switches: 2))?.support == "connected")
    rig.answer.withLock { $0 = .init() }
    rig.coordinator.devicesChanged()
    try #require(await rig.events.next("card", occurrence: 2))
    #expect(!mode.isShown && rig.coordinator.facts(.init()) == nil)
  }

  @Test("A headset that is not ready when it connects is asked again at once")
  func slowConnect() async throws {
    let rig = Rig(recheck: .seconds(600), settle: .milliseconds(10))
    defer { rig.finish() }
    rig.answer.withLock { $0.support = .connected }
    try await rig.start()
    try #require(await rig.events.next("card"))
    rig.answer.withLock { $0.support = .ready }
    #expect(await rig.events.next("prepare"))
  }

  @Test("A block gives the headset back to normal use. The mode comes back when the block ends")
  func blocked() async throws {
    let rig = Rig(recheck: .milliseconds(10))
    defer { rig.finish() }
    let mode = FastBluetoothMode(settings: rig.settings, devices: rig.inventory.list)
    try await rig.start()
    try #require(await rig.events.next("prepare"))
    #expect(mode.closesSelectedMic && mode.blockedInput == nil)
    rig.answer.withLock { $0.support = .blocked }
    try #require(await rig.events.next("release"))
    #expect(rig.audio.fastBluetoothInputUIDs.isEmpty && !mode.closesSelectedMic)
    #expect(mode.blockedInput?.uid == "pair" && mode.choices.map(\.id) == ["pair"])
    #expect(rig.settings.fastBluetoothByDeviceUID == ["pair": "Air"])
    let facts = try #require(rig.coordinator.facts(.init()))
    #expect(facts.support == "blocked" && facts.on && facts.model == "2027")
    let counts = ["pair", "other"].map {
      rig.coordinator.facts(.init(headset: $0, switches: 2, start: .lowRate))
    }
    #expect(counts.map { $0?.switches } == [2, 0] && counts[1]?.start == nil)
    // Another saved headset must not take the row that explains the block.
    #expect(mode.mainChoice?.id == "pair")
    rig.settings.setFastBluetooth(false, for: "pair", name: "Air")
    rig.settings.setFastBluetooth(true, for: "other", name: "Second")
    #expect(mode.mainChoice == nil && mode.choices.map(\.id) == ["other"])
    rig.settings.setFastBluetooth(false, for: "other", name: "Second")
    rig.settings.setFastBluetooth(true, for: "pair", name: "Air")
    let before = rig.events.all.filter { $0 == "prepare" }.count
    rig.answer.withLock { $0.support = .ready }
    try #require(await rig.events.next("prepare", occurrence: before + 1))
    #expect(rig.audio.fastBluetoothInputUIDs == ["pair"] && mode.blockedInput == nil)
  }

  @Test("Only recent activity can open a connection. Ten idle minutes, or two, end it",
    arguments: [(FastBluetoothKind.twoWay, 600.0), (.ordinary, 120)])
  func activity(_ kind: FastBluetoothKind, _ limit: Double) async throws {
    let rig = Rig()
    defer { rig.finish() }
    rig.answer.withLock { $0.kind = kind }
    rig.age = 30
    try await rig.start()
    try #require(await rig.events.next("card"))
    #expect(!rig.events.all.contains("permission"))
    rig.age = 29.99
    rig.coordinator.devicesChanged()
    try #require(await rig.events.next("prepare"))
    rig.age = limit - 1
    rig.coordinator.devicesChanged()
    try #require(await rig.events.next("keep"))
    rig.age = limit
    rig.coordinator.devicesChanged()
    try #require(await rig.events.next("release"))
    #expect(rig.events.all.filter { $0 == "prepare" }.count == 1)
  }

  @Test("A headset without the two-way mode never holds a press, and one without a pair is normal",
    arguments: ["no pair", "beside AirPods", "not the macOS input"])
  func ordinary(_ end: String) async throws {
    let rig = Rig()
    defer { rig.finish() }
    let mode = FastBluetoothMode(settings: rig.settings, devices: rig.inventory.list)
    rig.answer.withLock { $0 = .init(support: .ready, kind: .ordinary, model: "9e:4066") }
    try await rig.start()
    try #require(await rig.events.next("prepare"))
    #expect(rig.audio.ordinaryBluetoothInputUIDs == ["pair"])
    #expect(rig.audio.fastBluetoothInputUIDs == ["pair"] && mode.isOrdinary && mode.closesSelectedMic)
    #expect(rig.coordinator.facts(.init())?.kind == "ordinary")
    rig.answer.withLock {
      $0 =
        end == "beside AirPods"
        ? .init(support: .connected, model: "2027", otherHeadset: true) : .init()
    }
    if end == "not the macOS input" { rig.settings.preferredInputDeviceIDOverride = "gone" }
    rig.coordinator.devicesChanged()
    try #require(await rig.events.next("release"))
    #expect(rig.audio.fastBluetoothInputUIDs.isEmpty && !mode.closesSelectedMic)
    #expect(rig.settings.fastBluetoothByDeviceUID == ["pair": "Air"])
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
      audio.lane = AudioUnitLane(label: "test.fast-bt")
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
