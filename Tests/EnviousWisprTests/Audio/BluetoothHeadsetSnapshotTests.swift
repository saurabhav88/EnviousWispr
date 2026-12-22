import CoreAudio
import Foundation
import Testing
import os

@testable import EnviousWisprAudio

/// An unsafe match can switch another headset or interrupt a call. An overbroad
/// veto leaves music degraded even with only the user's player running.
@Suite("Bluetooth headset eligibility and ownership", .tags(.productOutcome))
struct BluetoothHeadsetSnapshotTests {
  typealias Snapshot = BluetoothHeadsetSnapshot
  typealias Client = HeadsetClients.Process

  private static func fixture() -> Snapshot.Reads {
    Snapshot.Reads(
      word: { _, key in
        switch key {
        case kAudioHardwarePropertyDefaultInputDevice: 10
        case kAudioHardwarePropertyDefaultOutputDevice: 11
        case kAudioDevicePropertyTransportType: kAudioDeviceTransportTypeBluetooth
        case 0x6176_6370: 0x7461_636C
        default: nil
        }
      },
      string: { id, key in
        switch key {
        case kAudioDevicePropertyDeviceUID: id == 10 ? "one:input" : "one:output"
        case kAudioDevicePropertyModelUID: "2027 4c"
        default: nil
        }
      },
      devices: { [10, 11] }, related: { [$0] },
      liveRate: { id, scope, count in
        if id == 10 && scope == kAudioObjectPropertyScopeInput && count == 1 { return 24_000 }
        if id == 11 && scope == kAudioObjectPropertyScopeOutput && count == 2 { return 48_000 }
        return nil
      },
      stereo: { $0 == 11 ? .ready : .none }, musicRate: { _ in 44_100 }, mute: { _ in false },
      level: { _, index in [1: 0.45, 2: 0.39][index] },
      clients: { input, output in
        HeadsetClients(
          input: input, output: output, running: false, local: 42, processes: [50: playback])
      })
  }

  @Test("A model, a display name or a remembered input cannot select the output")
  func exactPair() throws {
    let source = Self.fixture()
    let sample = try #require(Snapshot.read(input: 10, using: source)).pair
    #expect(sample.eligible)
    #expect(sample.left == 0.45 && sample.right == 0.39)
    #expect(Snapshot.read(input: 20, using: source) == nil)
    var changed = source
    for (key, replacement) in [
      (kAudioDevicePropertyDeviceUID, "two:output"),
      (kAudioDevicePropertyDeviceUID, "one:input"),
      (kAudioDevicePropertyModelUID, "2027"),
      (kAudioDevicePropertyModelUID, "AirPods Pro 3"),
    ] {
      changed.string = { id, property in
        id == 11 && property == key ? replacement : source.string(id, property)
      }
      #expect(Snapshot.read(input: 10, using: changed) == nil)
    }
    changed = source
    changed.related = { _ in [10, 20] }
    #expect(Snapshot.read(input: 10, using: changed) == nil)
    changed = source
    changed.devices = { [10, 11, 12] }  // Same output UID twice.
    #expect(Snapshot.read(input: 10, using: changed) == nil)
    changed = source
    changed.word = { id, key in
      key == kAudioDevicePropertyTransportType
        ? kAudioDeviceTransportTypeBluetoothLE : source.word(id, key)
    }
    #expect(Snapshot.read(input: 10, using: changed) == nil)
  }

  @Test("A call has its own variable level, and even 48 kHz alone cannot prove the profile")
  func profileAndControls() throws {
    var hw = Self.fixture()
    hw.liveRate = { _, _, _ in 48_000 }
    let music = try #require(Snapshot.read(input: 10, using: hw)).pair
    #expect(music.eligible && music.high == false)
    let word = hw.word
    hw.word = { id, key in key == 0x6176_6370 ? 0x7473_636F : word(id, key) }
    #expect(Snapshot.read(input: 10, using: hw) == nil, "controls are still changing")
    hw.level = { _, index in index == 0 ? 0.44 : nil }
    let call = try #require(Snapshot.read(input: 10, using: hw)).pair
    #expect(call.high && call.master == 0.44 && call.eligible == false)
    hw.liveRate = { _, _, _ in 24_000 }
    let downgraded = try #require(Snapshot.read(input: 10, using: hw)).pair
    #expect(downgraded.mode == .call && downgraded.high == false)
    hw.level = { _, index in index == 0 ? .nan : nil }
    #expect(Snapshot.read(input: 10, using: hw) == nil)
  }

  @Test("Any model can use the mode when macOS allows it. A block never stops the way back")
  func macOSDecides() throws {
    var hw = Self.fixture()
    let (string, word) = (hw.string, hw.word)
    hw.string = { $1 == kAudioDevicePropertyModelUID ? "202d 4c" : string($0, $1) }
    hw.liveRate = { id, _, count in id == 10 ? 16_000 : count == 2 ? 44_100 : nil }
    #expect(try #require(Snapshot.read(input: 10, using: hw)).pair.eligible)
    for answer in [FastBluetoothSupport.none, .connected, .blocked] {
      hw.stereo = { _ in answer }
      #expect(try #require(Snapshot.read(input: 10, using: hw)).pair.eligible == false)
    }
    hw.word = { $1 == 0x6176_6370 ? 0x7473_636F : word($0, $1) }
    hw.level = { _, index in index == 0 ? 0.44 : nil }
    hw.liveRate = { _, _, _ in 48_000 }
    let held = try #require(Snapshot.read(input: 10, using: hw)).pair
    #expect(held.high && held.resumable)
    hw.liveRate = { id, _, count in id == 11 && count == 2 ? nil : 48_000 }
    let mono = try #require(Snapshot.read(input: 10, using: hw)).pair
    #expect(mono.resumable && mono.high == false)
  }

  @Test("Only the selected pair can be ready. The usage value is a product code, never a name")
  func capabilityAnswer() {
    var hw = Self.fixture()
    let string = hw.string
    func answer(_ uid: String?) -> FastBluetoothCapability {
      Snapshot.capability(
        input: uid.map { AudioInputDevice(id: 10, name: "Pair", uid: $0, inputChannelCount: 1) },
        using: hw)
    }
    #expect(answer("one:input") == .init(support: .ready, model: "2027"))
    #expect(answer("other:input") == .init(support: .connected, model: "2027", otherHeadset: true))
    let word = hw.word
    hw.word = { $1 == kAudioHardwarePropertyDefaultOutputDevice ? 99 : word($0, $1) }
    #expect(answer("one:input") == .init(support: .connected, model: "2027"))
    hw.word = word
    #expect(answer(nil).support == .connected)
    hw.stereo = { $0 == 11 ? .blocked : .none }
    #expect(answer("one:input").support == .blocked && answer(nil).support == .connected)
    hw.string = { $1 == kAudioDevicePropertyModelUID ? "Sam's headset" : string($0, $1) }
    #expect(answer("one:input").model == "other")
    hw.string = { $1 == kAudioDevicePropertyModelUID ? "4066 9e" : string($0, $1) }
    hw.stereo = { _ in .none }
    #expect(answer("one:input") == .init(support: .ready, kind: .ordinary, model: "9e:4066"))
    // Nothing to offer until the person selects it: only its own dictation can use the mode.
    #expect(answer("other:input") == .init() && answer(nil) == .init())
  }

  @Test("A headset without the two-way mode is held at any call rate and never entered early",
    arguments: [8_000.0, 16_000, 32_000])
  func ordinaryHeadset(_ hz: Double) throws {
    var hw = Self.fixture()
    let word = hw.word
    hw.stereo = { _ in .none }
    hw.liveRate = { id, _, count in id == 10 ? hz : count == 2 ? 44_100 : nil }
    hw.level = { _, index in index == 0 ? 0.6 : nil }  // Its maker decides the controls.
    let music = try #require(Snapshot.read(input: 10, using: hw)).pair
    #expect(music.kind == .ordinary && music.musicHz == 44_100)
    #expect(!music.eligible && !music.resumable && !music.linkable)
    hw.word = { $1 == 0x6176_6370 ? 0x7473_636F : word($0, $1) }
    hw.liveRate = { _, _, count in count == 1 ? hz : nil }
    let call = try #require(Snapshot.read(input: 10, using: hw)).pair
    #expect(call.resumable && call.linkable && !call.high)
    // An unreadable answer must never turn AirPods into this kind.
    hw.stereo = { _ in .connected }
    #expect(Snapshot.read(input: 10, using: hw)?.pair.linkable != true)
  }

  @Test("Our own sounds are not music that needs its quality back")
  func playingElsewhere() {
    func elsewhere(_ id: UInt32, _ output: UInt32) -> Bool {
      let player = Client(running: true, recording: false, playing: true, inputs: [], outputs: [output])
      return HeadsetClients(input: 10, output: 11, running: false, local: 42, processes: [id: player])
        .playingElsewhere
    }
    #expect(elsewhere(50, 11) && !elsewhere(42, 11) && !elsewhere(50, 21))
  }

  private static let playback = Client(
    running: true, recording: false, playing: true, inputs: [], outputs: [11])
  private static let dictation = Client(
    running: true, recording: true, playing: false, inputs: [10], outputs: [])

  @Test("A laptop-mic call with an unverified output cannot prove the headset is idle")
  func unknownCallOutput() {
    let browser = Client(running: true, recording: true, playing: true, inputs: [20], outputs: [])
    let clients = HeadsetClients(
      input: 10, output: 11, running: false, local: 42, processes: [50: browser])
    #expect(clients.activity == nil)
  }

  @Test("A call using the Mac mic blocks the headset it plays through, even before speech")
  func laptopMicrophoneCall() {
    func occupancy(_ id: UInt32, _ speakers: UInt32, active: Bool) -> Snapshot.Activity? {
      let browser = Client(
        running: active, recording: active, playing: active, inputs: [20], outputs: [speakers])
      return HeadsetClients(
        input: 10, output: 11, running: false, local: 42, processes: [id: browser]
      ).activity
    }
    #expect(occupancy(50, 11, active: true) == .foreign)
    #expect(occupancy(50, 11, active: false) == .foreign)
    #expect(occupancy(50, 21, active: true) == .idle)
    #expect(occupancy(42, 11, active: true) == .own)
  }

  @Test("A named input elsewhere and playback are allowed. Unknown or overlapping use vetoes")
  func microphoneMembership() {
    func activity(_ processes: [UInt32: Client], running: Bool = false) -> Snapshot.Activity? {
      HeadsetClients(input: 10, output: 11, running: running, local: 42, processes: processes)
        .activity
    }
    let other = Client(running: true, recording: true, playing: false, inputs: [20], outputs: [])
    let silent = Client(running: true, recording: false, playing: false, inputs: [10], outputs: [])
    #expect(activity([50: Self.playback, 60: other]) == .idle)
    #expect(activity([42: Self.dictation, 60: other], running: true) == .own)
    #expect(activity([42: Self.dictation, 50: silent], running: true) == .foreign)
    #expect(activity([50: silent]) == .foreign)
    #expect(activity([42: silent]) == .own)
    #expect(activity([50: Self.playback], running: true) == nil)
    #expect(activity([:]) == nil)
    // A recorder of system sound has no device. It cannot excuse a running mic nobody explains.
    let sound = Client(running: true, recording: true, playing: false, inputs: [], outputs: [])
    #expect(activity([50: Self.playback, 60: sound]) == .idle)
    #expect(activity([42: Self.dictation, 60: sound], running: true) == .own)
    #expect(activity([50: Self.playback, 60: sound], running: true) == nil)
    #expect(activity([50: silent, 60: sound]) == .foreign)
  }

  @Test("A new observer on a headset in call mode can witness only the return")
  func resumedObservation() throws {
    let driver = Driver()
    driver.mode.withLock { $0 = .call }
    driver.clients.withLock { $0[42] = Self.dictation }
    let watch = try #require(try driver.install(afterSample: {}))
    defer { watch.stop() }
    #expect(watch.profileEvents == 1)
    #expect(!watch.permitsCommand(profileEvents: 0) && !watch.permitsCommand(profileEvents: 1))
    driver.clients.withLock { $0[42] = Self.playback }
    try driver.event(10, kAudioDevicePropertyDeviceIsRunningSomewhere)()
    driver.queue.sync {}
    try #require(watch.beginCommand(profileEvents: 1))
    driver.mode.withLock { $0 = .music }
    try driver.event(11, 0x6176_6370)()
    driver.queue.sync {}
    #expect(watch.confirmChange(profileEvents: 2))
  }

  /// Retain exactly the native argument tuple. No real listener or device access.
  final class Driver: Sendable {
    typealias Registration = HALUnitResources.ListenerRegistration
    let queue = DispatchQueue(label: "test.headset")
    let listeners = OSAllocatedUnfairLock(uncheckedState: [Registration]())
    let clients = OSAllocatedUnfairLock<[AudioObjectID: Client]>(
      initialState: [50: playback, 42: playback])
    let notifications = OSAllocatedUnfairLock(initialState: 0)
    let mode = OSAllocatedUnfairLock<Snapshot.Mode?>(initialState: .music)
    let refuseClient = OSAllocatedUnfairLock<AudioObjectID?>(initialState: nil)

    let reads = OSAllocatedUnfairLock(initialState: 0)

    func start() throws -> BluetoothHeadsetObservation {
      let watch = try install(afterSample: {})
      return try #require(watch)
    }

    func install(afterSample: () -> Void) throws -> BluetoothHeadsetObservation? {
      let readClients: @Sendable () -> HeadsetClients = { [clients, reads] in
        reads.withLock { $0 += 1 }
        let roster = clients.withLock { $0 }
        return HeadsetClients(
          input: 10, output: 11, running: roster[42]?.inputs.contains(10) == true, local: 42,
          processes: roster)
      }
      var hw = fixture()
      hw.clients = { _, _ in readClients() }
      if mode.withLock({ $0 == .call }) {
        let word = hw.word
        hw.word = { $1 == 0x6176_6370 ? 0x7473_636F : word($0, $1) }
        hw.level = { _, index in index == 0 ? 0.44 : nil }
        let rate = hw.liveRate
        hw.liveRate = { $0 == 10 ? rate($0, $1, $2).map { _ in 48_000 } : rate($0, $1, $2) }
      }
      let first = try #require(Snapshot.read(input: 10, using: hw))
      afterSample()
      let native = HALNativeCalls(
        stop: { _ in -1 }, uninitialize: { _ in -1 }, dispose: { _ in -1 },
        addListener: { [listeners, refuseClient] id, address, queue, block in
          if refuseClient.withLock({ $0 == id }) { return kAudioHardwareBadObjectError }
          listeners.withLockUnchecked {
            $0.append(.init(object: id, address: address, queue: queue, block: block))
          }
          return noErr
        },
        removeListener: { [listeners] id, address, queue, block in
          listeners.withLockUnchecked {
            $0.removeAll {
              $0.object == id && $0.queue === queue
                && $0.address.mSelector == address.mSelector && $0.address.mScope == address.mScope
                && $0.address.mElement == address.mElement
                && ObjectIdentifier($0.block as AnyObject) == ObjectIdentifier(block as AnyObject)
            }
          }
          return noErr
        },
        storageReleased: {}, isRunning: { _ in false })
      return BluetoothHeadsetObservation(
        initial: first, native: native, worker: queue, clients: readClients,
        readProfile: { [mode] in mode.withLock { $0 } },
        changed: { [notifications] in notifications.withLock { $0 += 1 } })
    }

    func event(
      _ id: UInt32, _ selector: UInt32, scope: UInt32 = kAudioObjectPropertyScopeGlobal,
      copies: Int = 1
    ) throws -> () -> Void
    {
      let item = try #require(
        listeners.withLockUnchecked { entries in
          entries.first {
            $0.object == id && $0.address.mSelector == selector && $0.address.mScope == scope
          }
        })
      return {
        let addresses = Array(repeating: item.address, count: copies)
        addresses.withUnsafeBufferPointer { item.block(UInt32(copies), $0.baseAddress!) }
      }
    }
  }

  @Test("A cold press shares the first client scan but never trusts it after subscribing")
  func clientHandoff() throws {
    let driver = Driver()
    let watch = try driver.start()
    defer { watch.stop() }
    #expect(driver.reads.withLock { $0 } == 2)
    #expect(watch.permitsCommand(profileEvents: 0))

    for (id, client) in [(60, Self.playback), (50, Self.dictation)] {
      let changed = Driver()
      let stale = try changed.install {
        changed.clients.withLock { $0[UInt32(id)] = client }
      }
      #expect(stale == nil)
      stale?.stop()
      changed.queue.sync {}
      #expect(changed.listeners.withLockUnchecked { $0.isEmpty })
    }
  }

  @Test("Repeated notices for one confirmed switch allow one return", arguments: [[2], [1, 1]])
  func repeatedProfileNotices(_ deliveries: [Int]) throws {
    let driver = Driver()
    let watch = try driver.start()
    defer { watch.stop() }
    for step in 0...1 {
      try #require(watch.beginCommand(profileEvents: step))
      #expect(!watch.sawProfileNotice)
      #expect(!watch.confirmChange(profileEvents: step + 1))
      driver.mode.withLock { $0 = step == 0 ? .call : .music }
      for count in deliveries {
        let notify = try driver.event(11, 0x6176_6370, copies: count)
        driver.queue.sync {
          notify()
          #expect(watch.sawProfileNotice)
          #expect(!watch.confirmChange(profileEvents: step + 1))
        }
        driver.queue.sync {}
      }
      #expect(watch.profileEvents == step + 1)
      try #require(watch.confirmChange(profileEvents: step + 1))
      #expect(!watch.beginCommand(profileEvents: step))
    }
    #expect(!watch.invalidated)
  }

  @Test("A reversal, unknown reading or out-of-window notice permanently cancels return",
    arguments: ["reverse", "unknown", "late"])
  func ambiguousProfile(_ reason: String) throws {
    let driver = Driver()
    let watch = try driver.start()
    defer { watch.stop() }
    let notice = try driver.event(11, 0x6176_6370)
    try #require(watch.beginCommand(profileEvents: 0))
    driver.mode.withLock { $0 = .call }
    notice()
    driver.queue.sync {}
    if reason == "late" {
      try #require(watch.confirmChange(profileEvents: 1))
    } else {
      driver.mode.withLock { $0 = reason == "unknown" ? nil : .music }
      notice()
      driver.queue.sync {}
      #expect(watch.sawProfileNotice && watch.invalidated)
    }
    driver.mode.withLock { $0 = .call }
    notice()
    driver.queue.sync {}
    #expect(watch.invalidated)
    #expect(!watch.confirmChange(profileEvents: 1))
    #expect(!watch.beginCommand(profileEvents: 1))
  }

  @Test("Losing input coverage when a player connects withholds the return command")
  func missingCoverage() throws {
    let driver = Driver()
    let watch = try driver.start()
    driver.clients.withLock { $0[60] = Self.playback }
    driver.refuseClient.withLock { $0 = 60 }
    try driver.event(UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)()
    driver.queue.sync {}
    #expect(watch.invalidated)
    #expect(watch.permitsCommand(profileEvents: 0) == false)
    watch.stop()
  }

  @Test("A silent attachment needs independent proof for the same process",
    arguments: [UInt32(0), 42, 50])
  func disabledHolder(_ proof: UInt32) throws {
    let driver = Driver()
    let watch = try driver.start()
    defer { watch.stop() }
    let roster = try driver.event(
      UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
    let running = try driver.event(10, kAudioDevicePropertyDeviceIsRunningSomewhere)
    driver.clients.withLock {
      $0[42] = Client(running: true, recording: false, playing: false, inputs: [10], outputs: [])
    }
    running()
    driver.queue.sync {}
    watch.setVerifiedStandby(proof == 0 ? nil : proof)
    driver.queue.sync {
      driver.clients.withLock {
        $0[60] = Client(running: false, recording: false, playing: false, inputs: [], outputs: [])
      }
      roster()
      roster()
    }
    driver.queue.sync {}
    #expect(watch.invalidated == (proof != 42))
    watch.setVerifiedStandby(nil)
    driver.queue.sync {
      driver.clients.withLock { $0[60] = nil }
      roster()
      roster()
    }
    driver.queue.sync {}
    #expect(watch.invalidated)
  }

  @Test("A passive client already present at setup can leave while verified standby continues",
    arguments: ["idle", "initially busy", "changed at install", "used", "replaced", "unverified"])
  func initialClientDeparture(_ kind: String) throws {
    let driver = Driver()
    let idle = Client(running: false, recording: false, playing: false, inputs: [], outputs: [])
    driver.clients.withLock { $0[60] = kind == "initially busy" ? Self.playback : idle }
    let installed = try driver.install {
      driver.clients.withLock { $0[60] = kind == "changed at install" ? Self.playback : idle }
    }
    let watch = try #require(installed)
    defer { watch.stop() }
    try #require(watch.beginCommand(profileEvents: 0))
    driver.mode.withLock { $0 = .call }
    try driver.event(11, 0x6176_6370)()
    driver.queue.sync {}
    try #require(watch.confirmChange(profileEvents: 1))
    let running = try driver.event(10, kAudioDevicePropertyDeviceIsRunningSomewhere)
    driver.clients.withLock {
      $0[60] = idle
      $0[42] = Client(running: true, recording: false, playing: false, inputs: [10], outputs: [])
    }
    running()
    driver.queue.sync {}
    if kind != "unverified" { watch.setVerifiedStandby(42) }
    if kind == "used" {
      try driver.event(60, kAudioProcessPropertyIsRunning)()
      driver.queue.sync {}
    }
    try #require(watch.invalidated == false)
    let roster = try driver.event(
      UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
    driver.queue.sync {
      driver.clients.withLock {
        $0[60] = nil
        if kind == "replaced" { $0[61] = idle }
      }
      roster()
      roster()
      #expect(watch.pendingActivity)
    }
    driver.queue.sync {}
    #expect(watch.permitsCommand(profileEvents: 1) == false)
    let lost = watch.invalidated
    watch.setVerifiedStandby(nil)
    driver.clients.withLock { $0[42] = Self.playback }
    running()
    driver.queue.sync {}
    let canReturn = watch.beginCommand(profileEvents: 1)
    #expect(lost == (kind != "idle") && canReturn == (kind == "idle"))
  }

  @Test("Only fully observed idle arrivals can share a roster scan during recording",
    arguments: ["idle", "single", "hidden", "input", "late", "acquired", "install", "exit", "used"])
  func simultaneousClients(_ kind: String) throws {
    let driver = Driver()
    let watch = try driver.start()
    let roster = try driver.event(
      UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
    let running = try driver.event(10, kAudioDevicePropertyDeviceIsRunningSomewhere)
    try #require(watch.beginCommand(profileEvents: 0))
    driver.mode.withLock { $0 = .call }
    try driver.event(11, 0x6176_6370)()
    driver.queue.sync {}
    try #require(watch.confirmChange(profileEvents: 1))
    driver.clients.withLock { $0[42] = Self.dictation }
    running()
    driver.queue.sync {}
    let idle = Client(running: false, recording: false, playing: false, inputs: [], outputs: [])
    if kind == "install" { driver.refuseClient.withLock { $0 = 61 } }
    driver.queue.sync {
      driver.clients.withLock { $0[60] = idle }
      roster()
      if kind == "hidden" {
        driver.clients.withLock { $0[60] = nil }
      } else if kind != "single" {
        driver.clients.withLock { $0[61] = kind == "input" ? Self.dictation : idle }
        roster()
      }
      roster()
      #expect(watch.pendingActivity && !watch.permitsCommand(profileEvents: 1))
    }
    driver.queue.sync {}
    if kind == "exit" || kind == "used" {
      if kind == "used" {
        try driver.event(60, kAudioProcessPropertyIsRunning)()
        driver.queue.sync {}
      }
      for id: UInt32 in [60, 61] {
        driver.queue.sync {
          driver.clients.withLock { $0[id] = nil }
          roster()
          roster()
        }
        driver.queue.sync {}
      }
    }
    if kind == "late" { roster() }
    if kind == "acquired" {
      driver.clients.withLock { $0[60] = Self.dictation }
      try driver.event(60, kAudioProcessPropertyIsRunningInput)()
    }
    driver.queue.sync {}
    #expect(!watch.permitsCommand(profileEvents: 1))
    driver.clients.withLock { $0[42] = Self.playback }
    running()
    driver.queue.sync {}
    #expect(watch.beginCommand(profileEvents: 1) == ["idle", "single", "exit"].contains(kind))
    watch.stop()
    driver.queue.sync {}
    #expect(driver.listeners.withLockUnchecked { $0.isEmpty })
  }

  @Test("A new client joining the same warm mic cancels authority even after it leaves")
  func lateForeignClient() throws {
    let driver = Driver()
    let watch = try driver.start()
    let roster = try driver.event(
      UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
    #expect(watch.permitsCommand(profileEvents: 0))
    driver.clients.withLock { $0[60] = Self.playback }
    driver.queue.sync {
      roster()
      #expect(watch.pendingActivity)
      #expect(watch.permitsCommand(profileEvents: 0) == false)
    }
    driver.queue.sync {}
    #expect(watch.pendingActivity == false)
    #expect(watch.permitsCommand(profileEvents: 0))
    #expect(watch.invalidated == false)
    driver.clients.withLock { $0[42] = Self.dictation }
    try driver.event(10, kAudioDevicePropertyDeviceIsRunningSomewhere)()
    driver.queue.sync {}
    #expect(watch.invalidated == false)
    let membership = try driver.event(
      60, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)
    driver.clients.withLock { $0[60] = Self.dictation }
    membership()
    driver.queue.sync {}
    driver.clients.withLock { $0[60] = Self.playback }
    membership()
    driver.queue.sync {}
    #expect(watch.invalidated)
    #expect(watch.permitsCommand(profileEvents: 0) == false)
    let notices = driver.notifications.withLock { $0 }
    watch.stop()
    driver.queue.sync {}
    #expect(driver.listeners.withLockUnchecked { $0.isEmpty })
    roster()
    #expect(driver.notifications.withLock { $0 } == notices)
  }

  @Test("A normal local mic start and stop keep coverage. A lost client or daemon reset ends it")
  func uninterruptedCoverage() throws {
    let driver = Driver()
    let watch = try driver.start()
    let profile = try driver.event(11, 0x6176_6370)
    try #require(watch.beginCommand(profileEvents: 0))
    driver.mode.withLock { $0 = .call }
    profile()
    driver.queue.sync {}
    try #require(watch.confirmChange(profileEvents: 1))
    #expect(watch.permitsCommand(profileEvents: 0) == false)
    let running = try driver.event(10, kAudioDevicePropertyDeviceIsRunningSomewhere)
    let membership = try driver.event(
      42, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)
    let streaming = try driver.event(42, kAudioProcessPropertyIsRunningInput)
    driver.clients.withLock { $0[42] = Self.dictation }
    streaming()
    membership()
    running()
    driver.queue.sync {}
    #expect(watch.permitsCommand(profileEvents: 1) == false)
    driver.clients.withLock { $0[42] = Self.playback }
    running()
    membership()
    streaming()
    driver.queue.sync {}
    #expect(watch.invalidated == false)
    try #require(watch.beginCommand(profileEvents: 1))
    driver.mode.withLock { $0 = .music }
    profile()
    driver.queue.sync {}
    try #require(watch.confirmChange(profileEvents: 2))
    #expect(watch.profileEvents == 2)
    #expect(watch.permitsCommand(profileEvents: 1) == false)
    try driver.event(50, kAudioProcessPropertyIsRunningInput)()
    driver.queue.sync {}
    #expect(watch.invalidated, "an unexplained input event followed by silence cannot prove idle")
    watch.stop()
    driver.queue.sync {}
    let next = try driver.start()
    try driver.event(UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyServiceRestarted)()
    #expect(next.invalidated)
    next.stop()
  }

  @Test("Changing only a browser call's output during warm dictation revokes the later return")
  func interveningHeadsetCall() throws {
    let driver = Driver()
    let elsewhere = Client(
      running: true, recording: true, playing: true, inputs: [20], outputs: [21])
    driver.clients.withLock { $0[50] = elsewhere }
    let watch = try driver.start()
    defer { watch.stop() }
    let output = try driver.event(
      50, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput)
    let running = try driver.event(10, kAudioDevicePropertyDeviceIsRunningSomewhere)
    driver.clients.withLock { $0[42] = Self.dictation }
    running()
    driver.queue.sync {}
    #expect(watch.invalidated == false)
    driver.clients.withLock {
      $0[50] = Client(running: true, recording: true, playing: true, inputs: [20], outputs: [11])
    }
    output()
    driver.queue.sync {}
    driver.clients.withLock {
      $0[50] = elsewhere
      $0[42] = Self.playback
    }
    output()
    running()
    driver.queue.sync {}
    #expect(watch.invalidated)
    #expect(watch.permitsCommand(profileEvents: 0) == false)
  }

  @Test("Only a known headset player can restart during an issued switch")
  func playbackRestart() throws {
    let driver = Driver()
    let watch = try driver.start()
    defer { watch.stop() }
    let output = try driver.event(
      50, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput)
    let io = try driver.event(50, kAudioProcessPropertyIsRunning)
    try #require(watch.beginCommand(profileEvents: 0))
    for row in [
      Client(running: true, recording: false, playing: true, inputs: [], outputs: []),
      Client(running: true, recording: false, playing: false, inputs: [], outputs: []),
      Client(running: false, recording: false, playing: true, inputs: [], outputs: [11]),
    ] {
      let admission = HeadsetClients(
        input: 10, output: 11, running: false, local: 42, processes: [50: row])
      #expect(admission.activity == nil, "command and settlement reads remain strict")
      driver.clients.withLock { $0[50] = row }
      driver.queue.sync {
        output()
        io()
        #expect(watch.pendingActivity)
      }
      driver.queue.sync {}
      #expect(!watch.invalidated)
    }
    driver.clients.withLock { $0[50] = Self.playback }
    driver.mode.withLock { $0 = .call }
    try driver.event(11, 0x6176_6370)()
    driver.queue.sync {}
    try #require(watch.confirmChange(profileEvents: 1))
    #expect(watch.beginCommand(profileEvents: 1))
  }

  @Test("A playback restart cannot hide a call or an unexplained input",
    arguments: ["input", "recording", "call", "other", "outside", "new", "uncovered"])
  func playbackVeto(_ reason: String) throws {
    let driver = Driver()
    if reason == "new" {
      driver.clients.withLock {
        $0[50] = Client(running: false, recording: false, playing: false, inputs: [], outputs: [])
      }
    }
    let watch = try driver.start()
    defer { watch.stop() }
    if reason != "outside" { try #require(watch.beginCommand(profileEvents: 0)) }
    let scope = reason == "input" ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
    let notify = try driver.event(50, kAudioProcessPropertyDevices, scope: scope)
    driver.clients.withLock { roster in
      roster[50] = Client(
        running: true, recording: reason == "recording", playing: true,
        inputs: reason == "call" ? [20] : [], outputs: [])
      if reason == "other" { roster[42] = Self.dictation }
      if reason == "uncovered" { roster[60] = Self.playback }
    }
    notify()
    driver.queue.sync {}
    #expect(watch.invalidated)
    #expect(!watch.permitsCommand(profileEvents: 1))
  }

  @Test("A player may close and reopen the headset without covering an unrelated input event")
  func independentPlayback() throws {
    let driver = Driver()
    let watch = try driver.start()
    defer { watch.stop() }
    let output = try driver.event(
      50, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput)
    let playing = try driver.event(50, kAudioProcessPropertyIsRunningOutput)
    driver.clients.withLock {
      $0[50] = Client(running: false, recording: false, playing: false, inputs: [], outputs: [])
    }
    output()
    playing()
    driver.queue.sync {}
    #expect(watch.permitsCommand(profileEvents: 0))
    driver.clients.withLock { $0[50] = Self.playback }
    playing()
    output()
    driver.queue.sync {}
    #expect(watch.permitsCommand(profileEvents: 0))
    try driver.event(50, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)()
    driver.queue.sync {}
    #expect(watch.invalidated)
  }
}
