import CoreAudio
import Foundation
import Testing
import os

@testable import EnviousWisprAudio

/// #4021: the frozen device facts the microphone list, menu, Settings and Bluetooth card read
/// instead of asking Core Audio on the main thread. When these fail, the user sees a wrong or
/// missing microphone, a pinned microphone reset after a failed read, or the wrong Bluetooth tip.
@Suite("Audio device snapshot reader", .tags(.productOutcome))
struct AudioDeviceSnapshotReaderTests {
  struct FakeDevice {
    var channels: Int?
    var name: String?
    var uid: String?
    var transport: UInt32?
  }

  /// Fake Core Audio that also counts every read, to prove one pass and no hidden re-reads.
  final class FakeHAL: Sendable {
    let list: [AudioDeviceID]?
    let devices: [AudioDeviceID: FakeDevice]
    let defaultID: AudioDeviceID?
    let defaultOutputID: AudioDeviceID?
    private let counts = OSAllocatedUnfairLock(initialState: [String: Int]())

    init(
      list: [AudioDeviceID]?,
      devices: [AudioDeviceID: FakeDevice],
      defaultID: AudioDeviceID?,
      defaultOutputID: AudioDeviceID? = nil
    ) {
      self.list = list
      self.devices = devices
      self.defaultID = defaultID
      self.defaultOutputID = defaultOutputID
    }

    func count(_ key: String) -> Int { counts.withLock { $0[key, default: 0] } }
    private func bump(_ key: String) { counts.withLock { $0[key, default: 0] += 1 } }

    var reads: AudioDeviceSnapshotReader.PropertyReads {
      .init(
        systemDeviceIDs: {
          self.bump("list")
          return self.list
        },
        inputChannelCount: {
          self.bump("channels-\($0)")
          return self.devices[$0]?.channels
        },
        name: {
          self.bump("name-\($0)")
          return self.devices[$0]?.name
        },
        uid: {
          self.bump("uid-\($0)")
          return self.devices[$0]?.uid
        },
        transport: {
          self.bump("transport-\($0)")
          return self.devices[$0]?.transport
        },
        defaultInputDeviceID: {
          self.bump("default")
          return self.defaultID
        },
        defaultOutputDeviceID: {
          self.bump("defaultOutput")
          return self.defaultOutputID
        })
    }
  }

  static let builtIn = FakeDevice(
    channels: 1, name: "MacBook Pro Microphone", uid: "BuiltInMicrophoneDevice",
    transport: kAudioDeviceTransportTypeBuiltIn)
  static let usb = FakeDevice(
    channels: 2, name: "USB Mic", uid: "usb-1", transport: kAudioDeviceTransportTypeUSB)
  static let headset = FakeDevice(
    channels: 1, name: "AirPods", uid: "bt-1", transport: kAudioDeviceTransportTypeBluetooth)
  static let virtual = FakeDevice(
    channels: 2, name: "Meeting Audio", uid: "virtual-1",
    transport: kAudioDeviceTransportTypeVirtual)

  @Test(
    "Display list keeps system order, input filter, names, Unknown fallback, channels and labels")
  func displayInventory() {
    var unnamed = Self.usb
    unnamed.name = nil
    let outputOnly = FakeDevice(
      channels: 0, name: "Speakers", uid: "out-1", transport: kAudioDeviceTransportTypeBuiltIn)
    let hal = FakeHAL(
      list: [3, 1, 2], devices: [3: Self.builtIn, 1: outputOnly, 2: unnamed], defaultID: 3)
    let snapshot = AudioDeviceSnapshotReader.read(hal.reads)

    #expect(snapshot.displayDevices.map(\.id) == [3, 2])
    #expect(snapshot.displayDevices.map(\.name) == ["MacBook Pro Microphone", "Unknown"])
    #expect(snapshot.displayDevices.map(\.inputChannelCount) == [1, 2])
    #expect(snapshot.transportLabel(forUID: "BuiltInMicrophoneDevice") == "built_in")
    #expect(snapshot.transportLabel(forUID: "usb-1") == "usb")
    #expect(snapshot.transportLabel(forUID: "out-1") == nil, "an output-only device is not listed")
    #expect(snapshot.provesAbsence)
  }

  @Test("A failed UID read keeps the device listed but blocks proof of absence")
  func failedIdentityRead() {
    var noUID = Self.usb
    noUID.uid = nil
    let hal = FakeHAL(list: [1, 2], devices: [1: Self.builtIn, 2: noUID], defaultID: 1)
    let snapshot = AudioDeviceSnapshotReader.read(hal.reads)

    #expect(snapshot.devices.map(\.uid) == ["BuiltInMicrophoneDevice", nil])
    #expect(snapshot.displayDevices.map(\.uid) == ["BuiltInMicrophoneDevice", ""])
    #expect(snapshot.channelsComplete)
    #expect(snapshot.identitiesComplete == false)
    #expect(snapshot.provesAbsence == false)
  }

  @Test("List failure, partial inventory and a complete empty inventory are three different facts")
  func inventoryOutcomes() {
    let failed = AudioDeviceSnapshotReader.read(
      FakeHAL(list: nil, devices: [:], defaultID: nil).reads)
    #expect(failed.listReadSucceeded == false)
    #expect(failed.devices.isEmpty)
    #expect(failed.provesAbsence == false)

    var unreadable = Self.usb
    unreadable.channels = nil
    let partial = AudioDeviceSnapshotReader.read(
      FakeHAL(list: [1, 2], devices: [1: Self.builtIn, 2: unreadable], defaultID: 1).reads)
    #expect(partial.devices.map(\.id) == [1], "readable devices stay usable")
    #expect(partial.channelsComplete == false)
    #expect(partial.provesAbsence == false)

    let empty = AudioDeviceSnapshotReader.read(
      FakeHAL(list: [], devices: [:], defaultID: nil).reads)
    #expect(empty.listReadSucceeded)
    #expect(empty.devices.isEmpty)
    #expect(empty.provesAbsence, "a complete empty read is real absence")
  }

  @Test(
    "Auto follows the resolver: present default, virtual default diverted, no default falls back")
  func autoResolution() {
    let followsDefault = AudioDeviceSnapshotReader.read(
      FakeHAL(list: [1, 2], devices: [1: Self.builtIn, 2: Self.usb], defaultID: 2).reads)
    #expect(followsDefault.resolvedAutoDeviceID == 2)

    let diverted = AudioDeviceSnapshotReader.read(
      FakeHAL(list: [5, 1], devices: [5: Self.virtual, 1: Self.builtIn], defaultID: 5).reads)
    #expect(
      diverted.resolvedAutoDeviceID == 1,
      "#2022: a proven non-microphone default loses to a real one")

    let noDefault = AudioDeviceSnapshotReader.read(
      FakeHAL(list: [2, 1], devices: [1: Self.builtIn, 2: Self.usb], defaultID: nil).reads)
    #expect(
      noDefault.resolvedAutoDeviceID == 1, "#1714: no default prefers the built-in microphone")
  }

  @Test("Bluetooth answers: true, false and no answer for Auto and for a UID")
  func bluetoothAnswers() {
    let onHeadset = AudioDeviceSnapshotReader.read(
      FakeHAL(list: [1, 4], devices: [1: Self.builtIn, 4: Self.headset], defaultID: 4).reads)
    #expect(onHeadset.autoInputIsBluetooth == true)
    #expect(onHeadset.uidIsBluetooth("bt-1") == true)
    #expect(onHeadset.uidIsBluetooth("BuiltInMicrophoneDevice") == false)
    #expect(
      onHeadset.uidIsBluetooth("gone") == nil, "an unlisted UID falls back to Auto in the presenter"
    )

    let onBuiltIn = AudioDeviceSnapshotReader.read(
      FakeHAL(list: [1], devices: [1: Self.builtIn], defaultID: 1).reads)
    #expect(onBuiltIn.autoInputIsBluetooth == false)

    let nothing = AudioDeviceSnapshotReader.read(
      FakeHAL(list: [], devices: [:], defaultID: nil).reads)
    #expect(nothing.autoInputIsBluetooth == nil)

    // An unreadable transport on a FOUND device answers false, never nil: nil means "unresolved"
    // and makes the presenter fall back to the Auto answer, which could show the wrong
    // Bluetooth tip (silent harm). Matches today's `isBluetoothDevice`.
    var unreadablePinned = Self.usb
    unreadablePinned.transport = nil
    let pinnedUnreadable = AudioDeviceSnapshotReader.read(
      FakeHAL(list: [2, 4], devices: [2: unreadablePinned, 4: Self.headset], defaultID: 4).reads)
    #expect(pinnedUnreadable.autoInputIsBluetooth == true)
    #expect(pinnedUnreadable.uidIsBluetooth("usb-1") == false)
    #expect(pinnedUnreadable.transportLabel(forUID: "usb-1") == nil)

    var unreadableDefault = Self.builtIn
    unreadableDefault.transport = nil
    let autoUnreadable = AudioDeviceSnapshotReader.read(
      FakeHAL(list: [1], devices: [1: unreadableDefault], defaultID: 1).reads)
    #expect(autoUnreadable.resolvedAutoDeviceID == 1)
    #expect(autoUnreadable.autoInputIsBluetooth == false)
  }

  @Test("One pass: the list and default are read once and each device property at most once")
  func noHiddenReReads() {
    let hal = FakeHAL(
      list: [5, 1, 4], devices: [5: Self.virtual, 1: Self.builtIn, 4: Self.headset], defaultID: 5,
      defaultOutputID: 4)
    let snapshot = AudioDeviceSnapshotReader.read(hal.reads)
    #expect(snapshot.resolvedAutoDeviceID == 1)
    #expect(snapshot.defaultInputDeviceUID == "virtual-1")
    #expect(snapshot.defaultOutputDeviceID == 4)
    #expect(snapshot.defaultOutputBluetoothState == .bluetooth)
    #expect(hal.count("list") == 1)
    #expect(hal.count("default") == 1)
    #expect(hal.count("defaultOutput") == 1)
    for id: AudioDeviceID in [5, 1, 4] {
      #expect(hal.count("channels-\(id)") == 1)
      #expect(hal.count("uid-\(id)") == 1)
      #expect(hal.count("transport-\(id)") == 1)
      #expect(hal.count("name-\(id)") == 1)
    }
  }

  @Test(
    "Shared input/output ID with unreadable transport memoizes nil and never re-reads; failed list populates default input/output facts"
  )
  func sharedUnreadableTransportAndFailedListDefaults() {
    var unreadableCombo = FakeDevice(
      channels: 1, name: "Combo", uid: "combo-1", transport: nil)
    let hal = FakeHAL(
      list: [7, 1], devices: [7: unreadableCombo, 1: Self.builtIn], defaultID: 7,
      defaultOutputID: 7)
    let snapshot = AudioDeviceSnapshotReader.read(hal.reads)

    #expect(snapshot.defaultInputDeviceUID == "combo-1")
    #expect(snapshot.defaultOutputDeviceID == 7)
    #expect(snapshot.defaultOutputDeviceTransport == nil)
    #expect(snapshot.defaultOutputBluetoothState == .unknown)
    #expect(snapshot.resolvedAutoDeviceID == 7)
    #expect(hal.count("transport-7") == 1, "unreadable nil transport must be memoized once")
    #expect(hal.count("uid-7") == 1, "UID read must be memoized once")

    unreadableCombo.transport = kAudioDeviceTransportTypeBuiltIn
    let failedList = FakeHAL(
      list: nil, devices: [7: unreadableCombo, 9: Self.headset], defaultID: 7, defaultOutputID: 9)
    let failedSnapshot = AudioDeviceSnapshotReader.read(failedList.reads)
    #expect(failedSnapshot.listReadSucceeded == false)
    #expect(failedSnapshot.defaultInputDeviceUID == "combo-1")
    #expect(failedSnapshot.defaultOutputDeviceID == 9)
    #expect(failedSnapshot.defaultOutputDeviceTransport == kAudioDeviceTransportTypeBluetooth)
    #expect(failedSnapshot.defaultOutputBluetoothState == .bluetooth)
    #expect(failedList.count("transport-7") == 1)
    #expect(failedList.count("transport-9") == 1)
    #expect(failedList.count("uid-7") == 1)
  }

  @Test("OutputBluetoothState distinguishes bluetooth, nonBluetooth, and unknown")
  func outputBluetoothStateTriState() {
    let speakers = FakeDevice(
      channels: 0, name: "Speakers", uid: "spk-1", transport: kAudioDeviceTransportTypeBuiltIn)
    let nonBT = AudioDeviceSnapshotReader.read(
      FakeHAL(
        list: [1, 10], devices: [1: Self.builtIn, 10: speakers], defaultID: 1, defaultOutputID: 10
      ).reads)
    #expect(nonBT.defaultOutputBluetoothState == .nonBluetooth)
    #expect(nonBT.defaultOutputTransportLabel == "built_in")

    let missingOutput = AudioDeviceSnapshotReader.read(
      FakeHAL(list: [1], devices: [1: Self.builtIn], defaultID: 1, defaultOutputID: nil).reads)
    #expect(missingOutput.defaultOutputBluetoothState == .unknown)
    #expect(missingOutput.defaultOutputTransportLabel == nil)
  }

  @Test(
    "AudioDeviceMonitor serializes Add/Remove off-main, removes registrations racing stop(), and suppresses post-stop callbacks"
  )
  func monitorStopReconcilesPostAddAndSuppressesCallbacks() {
    let queue = DispatchQueue(label: "test.audio-device-monitor")
    let enteredFirstAdd = DispatchSemaphore(value: 0)
    let releaseFirstAdd = DispatchSemaphore(value: 0)

    /// Immutable CoreAudio listener block box used only inside this test's lock-guarded recorder.
    struct BlockBox: @unchecked Sendable {
      let block: AudioObjectPropertyListenerBlock
    }

    final class Recorder: Sendable {
      struct State: Sendable {
        var added: [AudioObjectPropertySelector] = []
        var removed: [AudioObjectPropertySelector] = []
        var blocks: [BlockBox] = []
        var callbacks = 0
      }
      let lock = OSAllocatedUnfairLock(initialState: State())
    }
    let recorder = Recorder()

    let native = AudioDeviceMonitor.NativeListeners(
      add: { selector, _, block in
        let box = BlockBox(block: block)
        let isFirst = recorder.lock.withLock { state -> Bool in
          state.added.append(selector)
          state.blocks.append(box)
          return state.added.count == 1
        }
        if isFirst {
          enteredFirstAdd.signal()
          _ = releaseFirstAdd.wait(timeout: .now() + 5)
        }
        return noErr
      },
      remove: { selector, _, _ in
        recorder.lock.withLock { $0.removed.append(selector) }
        return noErr
      }
    )

    let monitor = AudioDeviceMonitor(listenerQueue: queue, native: native) {
      recorder.lock.withLock { $0.callbacks += 1 }
    }
    #expect(enteredFirstAdd.wait(timeout: .now() + 5) == .success)

    // Race stop() while the first Add is still executing on listenerQueue.
    monitor.stop()
    releaseFirstAdd.signal()
    queue.sync {}

    let snapshot = recorder.lock.withLock { ($0.added, $0.removed, $0.blocks) }
    #expect(snapshot.0.count == 1, "post-stop check prevents registering remaining selectors")
    #expect(snapshot.1 == snapshot.0, "the Add that raced stop() is immediately removed")

    // Even if CoreAudio delivers a late callback for the stopped block, it is suppressed.
    var dummyAddress = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDevices,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    snapshot.2.first?.block(1, &dummyAddress)
    #expect(recorder.lock.withLock { $0.callbacks } == 0)
  }
}
