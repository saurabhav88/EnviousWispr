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
        })
    }

    var outputReads: AudioDeviceSnapshotReader.OutputPropertyReads {
      .init(
        defaultOutputDeviceID: {
          self.bump("defaultOutput")
          return self.defaultOutputID
        },
        transport: {
          self.bump("outputTransport-\($0)")
          return self.devices[$0]?.transport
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

  @Test("One pass: input reads touch no output properties and output telemetry merges cleanly")
  func noHiddenReReads() {
    let hal = FakeHAL(
      list: [5, 1, 4], devices: [5: Self.virtual, 1: Self.builtIn, 4: Self.headset], defaultID: 5,
      defaultOutputID: 4)
    let inputOnly = AudioDeviceSnapshotReader.read(hal.reads)
    #expect(hal.count("defaultOutput") == 0, "input pass must never read default output")
    #expect(inputOnly.defaultOutputBluetoothState == .unknown)
    let snapshot = inputOnly.withOutputTelemetry(
      AudioDeviceSnapshotReader.readOutputTelemetry(hal.outputReads))
    #expect(snapshot.resolvedAutoDeviceID == 1)
    #expect(snapshot.defaultInputDeviceUID == "virtual-1")
    #expect(snapshot.defaultOutputDeviceID == 4)
    #expect(snapshot.defaultOutputBluetoothState == .bluetooth)
    #expect(hal.count("list") == 1)
    #expect(hal.count("default") == 1)
    #expect(hal.count("defaultOutput") == 1)
    #expect(hal.count("outputTransport-4") == 1)
    for id: AudioDeviceID in [5, 1, 4] {
      #expect(hal.count("channels-\(id)") == 1)
      #expect(hal.count("uid-\(id)") == 1)
      #expect(hal.count("transport-\(id)") == 1)
      #expect(hal.count("name-\(id)") == 1)
    }
  }

  @Test(
    "Unreadable transport memoizes nil and never re-reads; failed list populates default input and merged output facts"
  )
  func sharedUnreadableTransportAndFailedListDefaults() {
    var unreadableCombo = FakeDevice(
      channels: 1, name: "Combo", uid: "combo-1", transport: nil)
    let hal = FakeHAL(
      list: [7, 1], devices: [7: unreadableCombo, 1: Self.builtIn], defaultID: 7,
      defaultOutputID: 7)
    let snapshot = AudioDeviceSnapshotReader.read(hal.reads).withOutputTelemetry(
      AudioDeviceSnapshotReader.readOutputTelemetry(hal.outputReads))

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
    let failedSnapshot = AudioDeviceSnapshotReader.read(failedList.reads).withOutputTelemetry(
      AudioDeviceSnapshotReader.readOutputTelemetry(failedList.outputReads))
    #expect(failedSnapshot.listReadSucceeded == false)
    #expect(failedSnapshot.defaultInputDeviceUID == nil)
    #expect(failedSnapshot.defaultOutputDeviceID == 9)
    #expect(failedSnapshot.defaultOutputDeviceTransport == kAudioDeviceTransportTypeBluetooth)
    #expect(failedSnapshot.defaultOutputBluetoothState == .bluetooth)
    #expect(failedList.count("transport-7") == 1)
    #expect(failedList.count("outputTransport-9") == 1)
    #expect(failedList.count("uid-7") == 0, "diagnostic defaultInputUID must not read UID on failed list")

    let skippedDefault = FakeDevice(
      channels: nil, name: "Broken Default", uid: "broken-uid", transport: kAudioDeviceTransportTypeBuiltIn)
    let skippedHal = FakeHAL(
      list: [1, 8], devices: [1: Self.builtIn, 8: skippedDefault], defaultID: 8, defaultOutputID: nil)
    let skippedSnap = AudioDeviceSnapshotReader.read(skippedHal.reads)
    #expect(skippedSnap.devices.map(\.id) == [1] && skippedSnap.defaultInputDeviceUID == nil)
    #expect(skippedHal.count("uid-8") == 0, "unenumerated default input must not trigger diagnostic UID read")
  }

  @Test("OutputBluetoothState distinguishes bluetooth, nonBluetooth, and unknown (including kAudioDeviceTransportTypeUnknown)")
  func outputBluetoothStateTriState() {
    let speakers = FakeDevice(
      channels: 0, name: "Speakers", uid: "spk-1", transport: kAudioDeviceTransportTypeBuiltIn)
    let nonBTHal = FakeHAL(
      list: [1, 10], devices: [1: Self.builtIn, 10: speakers], defaultID: 1, defaultOutputID: 10)
    let nonBT = AudioDeviceSnapshotReader.read(nonBTHal.reads).withOutputTelemetry(
      AudioDeviceSnapshotReader.readOutputTelemetry(nonBTHal.outputReads))
    #expect(nonBT.defaultOutputBluetoothState == .nonBluetooth)
    #expect(nonBT.defaultOutputTransportLabel == "built_in")

    let explicitUnknown = FakeDevice(
      channels: 0, name: "Unknown Out", uid: "unk-1", transport: kAudioDeviceTransportTypeUnknown)
    let unknownHal = FakeHAL(
      list: [1, 11], devices: [1: Self.builtIn, 11: explicitUnknown], defaultID: 1,
      defaultOutputID: 11)
    let unknownTransport = AudioDeviceSnapshotReader.read(unknownHal.reads).withOutputTelemetry(
      AudioDeviceSnapshotReader.readOutputTelemetry(unknownHal.outputReads))
    #expect(unknownTransport.defaultOutputDeviceTransport == kAudioDeviceTransportTypeUnknown)
    #expect(unknownTransport.defaultOutputTransportLabel == "unknown")
    #expect(unknownTransport.defaultOutputBluetoothState == .unknown)

    let missingHal = FakeHAL(list: [1], devices: [1: Self.builtIn], defaultID: 1, defaultOutputID: nil)
    let missingOutput = AudioDeviceSnapshotReader.read(missingHal.reads).withOutputTelemetry(
      AudioDeviceSnapshotReader.readOutputTelemetry(missingHal.outputReads))
    #expect(missingOutput.defaultOutputBluetoothState == .unknown)
    #expect(missingOutput.defaultOutputTransportLabel == nil)
  }

  @Test(
    "AudioDeviceMonitor executes Add/Remove off-main on the injected queue with exact tuples, delivers live callbacks, reconciles stop() racing Add, and suppresses post-stop callbacks"
  )
  func monitorStopReconcilesPostAddAndSuppressesCallbacks() throws {
    let queueKey = DispatchSpecificKey<String>()
    let queue = DispatchQueue(label: "test.audio-device-monitor")
    queue.setSpecific(key: queueKey, value: "monitor-queue")
    let callbackQueue = DispatchQueue(label: "test.audio-device-monitor.callbacks")

    let initialRegistered = DispatchSemaphore(value: 0)
    let initialOutputRegistered = DispatchSemaphore(value: 0)
    let enteredRacedAdd = DispatchSemaphore(value: 0)
    let releaseRacedAdd = DispatchSemaphore(value: 0)
    let liveCallbackFired = DispatchSemaphore(value: 0)
    defer { releaseRacedAdd.signal() }

    /// Immutable CoreAudio listener block box used only inside this test's lock-guarded recorder.
    struct BlockBox: @unchecked Sendable {
      let block: AudioDeviceMonitor.ListenerBlock
      var identity: ObjectIdentifier { ObjectIdentifier(block as AnyObject) }
    }

    struct Record: Sendable, Hashable {
      let selector: AudioObjectPropertySelector
      let queueID: ObjectIdentifier
      let blockID: ObjectIdentifier
      let onExpectedQueue: Bool
      let offMain: Bool
    }

    final class Recorder: Sendable {
      struct State: Sendable {
        var added: [Record] = []
        var removed: [Record] = []
        var blocks: [BlockBox] = []
        var callbacks = 0
        var gateRacedAdd = false
        var gateExpired = false
      }
      let lock = OSAllocatedUnfairLock(initialState: State())
    }
    let recorder = Recorder()
    let expectedCallbackQueueID = ObjectIdentifier(callbackQueue)

    let native = AudioDeviceMonitor.NativeListeners(
      add: { selector, passedQueue, block in
        let box = BlockBox(block: block)
        let record = Record(
          selector: selector,
          queueID: ObjectIdentifier(passedQueue),
          blockID: box.identity,
          onExpectedQueue: DispatchQueue.getSpecific(key: queueKey) == "monitor-queue",
          offMain: Thread.isMainThread == false
        )
        let shouldGate = recorder.lock.withLock { state -> Bool in
          state.added.append(record)
          state.blocks.append(box)
          if state.gateRacedAdd {
            state.gateRacedAdd = false
            return true
          }
          return false
        }
        if shouldGate {
          enteredRacedAdd.signal()
          if releaseRacedAdd.wait(timeout: .now() + 5) == .timedOut {
            recorder.lock.withLock { $0.gateExpired = true }
          }
        }
        return noErr
      },
      remove: { selector, passedQueue, block in
        let box = BlockBox(block: block)
        let record = Record(
          selector: selector,
          queueID: ObjectIdentifier(passedQueue),
          blockID: box.identity,
          onExpectedQueue: DispatchQueue.getSpecific(key: queueKey) == "monitor-queue",
          offMain: Thread.isMainThread == false
        )
        recorder.lock.withLock { $0.removed.append(record) }
        return noErr
      }
    )

    let monitor = AudioDeviceMonitor(
      listenerQueue: queue,
      outputListenerQueue: queue,
      callbackQueue: callbackQueue,
      native: native,
      onDevicesChanged: {
        recorder.lock.withLock { $0.callbacks += 1 }
        liveCallbackFired.signal()
      },
      onListenersRegistered: { _ in
        initialRegistered.signal()
      },
      onOutputListenersRegistered: { _ in
        initialOutputRegistered.signal()
      }
    )
    #expect(initialRegistered.wait(timeout: .now() + 5) == .success)
    #expect(initialOutputRegistered.wait(timeout: .now() + 5) == .success)

    var dummyAddress = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDevices,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    // 1. Prove a live callback reaches the counter before stop().
    let initialBlock = try #require(recorder.lock.withLock { $0.blocks.first })
    initialBlock.block(1, &dummyAddress)
    #expect(liveCallbackFired.wait(timeout: .now() + 5) == .success)
    #expect(recorder.lock.withLock { $0.callbacks } == 1)

    // 2. Trigger reRegisterListeners() and gate its first Add, then race stop() against that Add.
    recorder.lock.withLock { $0.gateRacedAdd = true }
    _ = monitor.reRegisterListeners()
    #expect(enteredRacedAdd.wait(timeout: .now() + 5) == .success)
    monitor.stop()
    releaseRacedAdd.signal()
    queue.sync {}

    let state = recorder.lock.withLock { $0 }
    #expect(state.gateExpired == false, "test gate must be released by test, never timeout")
    // 3 initial Adds + 1 raced Add = 4 total Adds; remaining 2 selectors skipped after stop().
    #expect(state.added.count == 4)
    #expect(
      state.removed.count == state.added.count && Set(state.removed) == Set(state.added),
      "every Add tuple is removed with identical (selector, queue, block)")
    for record in state.added + state.removed {
      #expect(record.queueID == expectedCallbackQueueID && record.queueID != ObjectIdentifier(queue))
      #expect(record.onExpectedQueue)
      #expect(record.offMain)
    }

    // 3. A late callback delivered after stop() is suppressed (counter stays at 1).
    let racedBlock = try #require(state.blocks.last)
    racedBlock.block(1, &dummyAddress)
    #expect(recorder.lock.withLock { $0.callbacks } == 1)
  }
}
