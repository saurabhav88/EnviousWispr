import CoreAudio
import Foundation
import Testing
import os

@testable import EnviousWisprAppKit
@testable import EnviousWisprAudio

/// #4021: the microphone list refreshes off the main actor. When these fail, the user sees a
/// frozen app, a pinned microphone reset after a read that could not see it, or a list that
/// never updates after a stuck driver recovers.
@MainActor
@Suite("Audio device list snapshots", .tags(.productOutcome))
struct AudioDeviceListSnapshotTests {
  // MARK: Fixtures

  final class ManualDeadlines: Sendable {
    private let pending = OSAllocatedUnfairLock(initialState: [@Sendable () -> Void]())
    let events: Events
    init(events: Events) { self.events = events }
    func schedule(_: Duration, _ fire: @escaping @Sendable () -> Void) {
      pending.withLock { $0.append(fire) }
      events.send("deadline-registered")
    }
    func fireAll() {
      let fires = pending.withLock { pending -> [@Sendable () -> Void] in
        defer { pending = [] }
        return pending
      }
      for fire in fires { fire() }
    }
  }

  /// Every subject transition as a named event. `next(_:occurrence:)` waits until the event has
  /// happened that many times in total, so the order in which concurrent events arrive never
  /// matters; a fallback makes a broken subject fail the test instead of hanging it.
  final class Events: Sendable {
    private struct Waiter {
      let event: String
      let occurrence: Int
      let continuation: CheckedContinuation<Bool, Never>
    }
    private struct State {
      var seen: [String] = []
      var waiters: [UUID: Waiter] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func send(_ event: String) {
      let ready = state.withLock { state -> [CheckedContinuation<Bool, Never>] in
        state.seen.append(event)
        let count = state.seen.filter { $0 == event }.count
        let due = state.waiters.filter { $0.value.event == event && count >= $0.value.occurrence }
        for id in due.keys { state.waiters[id] = nil }
        return due.values.map(\.continuation)
      }
      for continuation in ready { continuation.resume(returning: true) }
    }

    var all: [String] { state.withLock { $0.seen } }

    func next(_ event: String, occurrence: Int = 1) async -> Bool {
      let id = UUID()
      return await withCheckedContinuation { continuation in
        let already = state.withLock { state -> Bool in
          if state.seen.filter({ $0 == event }).count >= occurrence { return true }
          state.waiters[id] = Waiter(event: event, occurrence: occurrence, continuation: continuation)
          return false
        }
        if already {
          continuation.resume(returning: true)
          return
        }
        let state = state
        // deadline-fallback: a missing subject event fails the test instead of hanging it.
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
          let expired = state.withLock { $0.waiters.removeValue(forKey: id) }
          expired?.continuation.resume(returning: false)
        }
      }
    }
  }

  /// One scripted read: its snapshot, and whether the test holds it at a gate.
  struct Scripted: Sendable {
    let snapshot: AudioDeviceSnapshot
    let gated: Bool
  }

  final class FakeReader: Sendable {
    private let script: OSAllocatedUnfairLock<[Scripted]>
    private let gates = OSAllocatedUnfairLock(initialState: [Int: DispatchSemaphore]())
    private let count = OSAllocatedUnfairLock(initialState: 0)
    private let expired = OSAllocatedUnfairLock(initialState: [Int]())
    let events: Events

    init(_ script: [Scripted], events: Events) {
      self.script = OSAllocatedUnfairLock(initialState: script)
      self.events = events
    }

    var reads: Int { count.withLock { $0 } }

    func open(_ index: Int) { gate(index).signal() }

    /// Indices of gated reads that were released by their fallback instead of by the test.
    var expiredGates: [Int] { expired.withLock { $0 } }

    /// Opens every gate so an early test exit never leaves a worker blocked.
    func openAll() {
      let all = gates.withLock { Array($0.values) }
      for gate in all { gate.signal() }
    }

    private func gate(_ index: Int) -> DispatchSemaphore {
      gates.withLock { gates in
        if let gate = gates[index] { return gate }
        let gate = DispatchSemaphore(value: 0)
        gates[index] = gate
        return gate
      }
    }

    func read() -> AudioDeviceSnapshot {
      let index = count.withLock { count -> Int in
        count += 1
        return count
      }
      let next = script.withLock { script -> Scripted? in
        script.isEmpty ? nil : script.removeFirst()
      }
      events.send("read-\(index)")
      guard let next else { return AudioDeviceListSnapshotTests.snapshot([]) }
      if next.gated {
        // deadline-fallback: releases a broken fixture; this is not a latency assertion.
        if gate(index).wait(timeout: .now() + 10) == .timedOut {
          expired.withLock { $0.append(index) }
          events.send("gate-expired-\(index)")
        }
      }
      return next.snapshot
    }
  }

  nonisolated static func device(_ id: AudioDeviceID, _ uid: String?) -> AudioDeviceSnapshot.Device {
    .init(
      id: id, name: "Mic \(id)", uid: uid, inputChannelCount: 1,
      rawTransport: kAudioDeviceTransportTypeUSB)
  }

  nonisolated static func snapshot(
    _ devices: [AudioDeviceSnapshot.Device], listRead: Bool = true, channelsComplete: Bool = true
  ) -> AudioDeviceSnapshot {
    AudioDeviceSnapshot(
      listReadSucceeded: listRead, devices: devices, channelsComplete: channelsComplete,
      identitiesComplete: devices.allSatisfy { $0.uid != nil },
      resolvedAutoDeviceID: devices.first?.id, defaultDeviceID: devices.first?.id,
      defaultDeviceTransport: devices.first?.rawTransport)
  }

  @MainActor
  struct Rig {
    let events = Events()
    let deadlines: ManualDeadlines
    let lane: CoreAudioQueryLane
    let reader: FakeReader
    let list: AudioDeviceList
    let reconciled = OSAllocatedUnfairLock(initialState: [[String]]())
    private final class RetryBox {
      var pending: [@MainActor () -> Void] = []
    }
    private let retryBox = RetryBox()

    @discardableResult
    func drainListReadRetries() -> Int {
      let work = retryBox.pending
      retryBox.pending = []
      work.forEach { $0() }
      return work.count
    }

    /// Call at the end of every test (in `defer`): releases all gates, and fails the test if
    /// any gated read was released by its fallback rather than by the test.
    func finish() {
      reader.openAll()
      let expired = reader.expiredGates
      if !expired.isEmpty { Issue.record("fixture gates expired instead of being released: \(expired)") }
    }

    init(_ script: [Scripted]) {
      deadlines = ManualDeadlines(events: events)
      let deadlines = deadlines
      lane = CoreAudioQueryLane(
        label: "test.device-list", scheduleDeadline: { deadlines.schedule($0, $1) },
        now: { ContinuousClock.now })
      reader = FakeReader(script, events: events)
      let reader = reader
      let events = events
      let retryBox = retryBox
      list = AudioDeviceList(
        lane: lane, choices: MicrophoneChoiceOwner(lane: lane), read: { reader.read() },
        outputTelemetryLane: CoreAudioQueryLane(label: "test.device-list.output"),
        readOutputTelemetry: {
          .init(defaultOutputDeviceID: 1, defaultOutputDeviceTransport: kAudioDeviceTransportTypeBuiltIn)
        },
        listReadRetryDelays: [.milliseconds(250), .milliseconds(500)],
        scheduleListReadRetry: { _, work in
          retryBox.pending.append(work)
          events.send("list-retry-scheduled")
        },
        startReading: false)
      let reconciled = reconciled
      list.onSnapshotApplied = { events.send("applied") }
      list.onDevicesChanged = { devices in
        reconciled.withLock { $0.append(devices.map(\.uid)) }
        events.send("reconciled")
      }
      list.onReadFinished = { result in events.send("finished-\(result)") }
    }
  }

  // MARK: Tests

  @Test(
    "Launch: nothing published or reconciled before the first snapshot; a complete one reconciles after it is applied"
  )
  func launchThenComplete() async {
    let rig = Rig([.init(snapshot: Self.snapshot([Self.device(1, "usb-1")]), gated: true)])
    defer { rig.finish() }
    rig.list.requestRefresh()
    #expect(await rig.events.next("read-1"))
    #expect(rig.list.hasSnapshot == false)
    #expect(rig.list.availableInputDevices.isEmpty)
    #expect(rig.reconciled.withLock { $0 }.isEmpty)

    rig.reader.open(1)
    #expect(await rig.events.next("finished-applied"))
    #expect(rig.list.availableInputDevices.map(\.uid) == ["usb-1"])
    #expect(rig.reconciled.withLock { $0 } == [["usb-1"]])
    let order = rig.events.all.filter {
      ["applied", "reconciled", "finished-applied"].contains($0)
    }
    #expect(
      order == ["applied", "reconciled", "finished-applied"],
      "facts are applied before anyone is told")
  }

  @Test(
    "A timed-out read keeps the old list; when the stuck read returns, a fresh read replaces it with no device event"
  )
  func timeoutThenRecovery() async {
    let rig = Rig([
      .init(snapshot: Self.snapshot([Self.device(1, "usb-1")]), gated: false),
      .init(snapshot: Self.snapshot([Self.device(9, "late")]), gated: true),
      .init(snapshot: Self.snapshot([Self.device(2, "usb-2")]), gated: false),
    ])
    defer { rig.finish() }
    rig.list.requestRefresh()
    #expect(await rig.events.next("finished-applied"))

    rig.list.requestRefresh()
    #expect(await rig.events.next("read-2"))
    #expect(await rig.events.next("deadline-registered", occurrence: 2))
    rig.deadlines.fireAll()
    #expect(await rig.events.next("finished-timedOut"))
    #expect(
      rig.list.availableInputDevices.map(\.uid) == ["usb-1"], "no answer keeps the last facts")

    rig.reader.open(2)
    #expect(await rig.events.next("read-3"), "recovery read starts once the stuck read returns")
    #expect(await rig.events.next("finished-applied", occurrence: 2))
    #expect(rig.list.availableInputDevices.map(\.uid) == ["usb-2"])
    #expect(rig.events.all.contains("gate-expired-2") == false)
    #expect(
      rig.reconciled.withLock { $0 } == [["usb-1"], ["usb-2"]],
      "the abandoned late value is never published")
  }

  @Test("A burst of requests during one read ends with exactly one follow-up read")
  func burstCoalesces() async {
    let rig = Rig([
      .init(snapshot: Self.snapshot([Self.device(1, "usb-1")]), gated: true),
      .init(snapshot: Self.snapshot([Self.device(2, "usb-2")]), gated: true),
    ])
    defer { rig.finish() }
    rig.list.requestRefresh()
    #expect(await rig.events.next("read-1"))
    #expect(rig.list.snapshotState.freshness == .missing)
    rig.list.requestRefresh()
    rig.list.requestRefresh()
    rig.reader.open(1)
    #expect(await rig.events.next("read-2"))
    // While the coalesced follow-up is pending, read-1 updated display facts only (`.stale`)
    // and did NOT publish `.current` routing facts, fire Bluetooth tip reconciliation, or run
    // absence reconciliation yet.
    #expect(rig.list.snapshotState.freshness == .stale)
    #expect(rig.list.snapshot == nil, "stale display-only facts must not expose list.snapshot")
    #expect(rig.list.availableInputDevices.map(\.uid) == ["usb-1"])
    #expect(rig.events.all.contains("applied") == false)
    #expect(rig.reconciled.withLock { $0 }.isEmpty)

    rig.reader.open(2)
    #expect(await rig.events.next("finished-applied", occurrence: 2))
    #expect(rig.reader.reads == 2)
    #expect(rig.list.snapshotState.freshness == .current)
    #expect(rig.list.snapshot != nil)
    #expect(rig.list.availableInputDevices.map(\.uid) == ["usb-2"])
    #expect(rig.events.all.filter { $0 == "applied" }.count == 1)
    #expect(rig.reconciled.withLock { $0 } == [["usb-2"]])
  }

  @Test("A refresh refused while another lane user holds the lane runs when that user finishes")
  func busyRecoversAfterOtherUser() async {
    let rig = Rig([.init(snapshot: Self.snapshot([Self.device(1, "usb-1")]), gated: false)])
    defer { rig.finish() }
    let otherGate = DispatchSemaphore(value: 0)
    let otherExpired = OSAllocatedUnfairLock(initialState: false)
    defer { otherGate.signal() }
    let otherEntered = Events()
    let other = Task {
      await rig.lane.bounded("choice_validation") { () -> Bool in
        otherEntered.send("entered")
        // deadline-fallback: releases a broken fixture; this is not a latency assertion.
        if otherGate.wait(timeout: .now() + 10) == .timedOut { otherExpired.withLock { $0 = true } }
        return true
      }
    }
    #expect(await otherEntered.next("entered"))
    rig.list.requestRefresh()
    #expect(await rig.events.next("finished-busy"))
    #expect(rig.reader.reads == 0, "a refused refresh never runs its read")
    otherGate.signal()
    _ = await other.value
    #expect(await rig.events.next("finished-applied"))
    #expect(rig.reader.reads == 1)
    #expect(rig.list.availableInputDevices.map(\.uid) == ["usb-1"])
    #expect(otherExpired.withLock { $0 } == false, "the test released the other lane user; its fallback did not")
  }

  @Test(
    "Partial inventory shows readable devices without reconciling; a failed list keeps old facts; complete empty reconciles []"
  )
  func inventoryOutcomes() async {
    let rig = Rig([
      .init(snapshot: Self.snapshot([Self.device(1, "usb-1")]), gated: false),
      .init(snapshot: Self.snapshot([Self.device(2, nil)]), gated: false),
      .init(snapshot: Self.snapshot([], listRead: false, channelsComplete: false), gated: false),
      .init(snapshot: Self.snapshot([]), gated: false),
    ])
    defer { rig.finish() }
    rig.list.requestRefresh()
    #expect(await rig.events.next("finished-applied"))

    rig.list.requestRefresh()
    #expect(await rig.events.next("finished-applied", occurrence: 2))
    #expect(
      rig.list.availableInputDevices.map(\.uid) == [""], "a partial read still shows what it read")
    #expect(rig.reconciled.withLock { $0 } == [["usb-1"]], "a partial read never reconciles")

    rig.list.requestRefresh()
    #expect(await rig.events.next("finished-listReadFailed"))
    #expect(
      rig.list.availableInputDevices.map(\.uid) == [""], "a failed list read keeps the last facts")
    #expect(rig.events.all.filter { $0 == "applied" }.count == 2)

    rig.list.requestRefresh()
    #expect(await rig.events.next("finished-applied", occurrence: 3))
    #expect(rig.list.availableInputDevices.isEmpty)
    #expect(
      rig.reconciled.withLock { $0 } == [["usb-1"], []], "a complete empty read is real absence")
  }

  @Test("Microphone facts: empty before the first snapshot, then the list, Auto device and labels from it")
  func microphoneFactsProjection() async {
    let rig = Rig([
      .init(
        snapshot: Self.snapshot([Self.device(1, "usb-1"), Self.device(2, "usb-2")]), gated: false)
    ])
    defer { rig.finish() }
    #expect(rig.list.microphoneFacts == .empty)
    rig.list.requestRefresh()
    #expect(await rig.events.next("finished-applied"))
    let facts = rig.list.microphoneFacts
    #expect(facts.devices.map(\.uid) == ["usb-1", "usb-2"])
    #expect(facts.resolvedAutoDeviceID == 1)
    #expect(facts.transportTokens == [1: "usb", 2: "usb"])
  }

  @Test(
    "Device-change refresh from idle marks cached facts stale immediately while retaining display data until replacement"
  )
  func idleRefreshMarksStaleImmediately() async {
    let rig = Rig([
      .init(snapshot: Self.snapshot([Self.device(1, "usb-1")]), gated: false),
      .init(snapshot: Self.snapshot([Self.device(2, "usb-2")]), gated: true),
    ])
    defer { rig.finish() }
    rig.list.requestRefresh()
    #expect(await rig.events.next("finished-applied"))
    #expect(rig.list.snapshotState.freshness == .current)

    // Starting a device-change refresh from idle marks cached facts `.stale` immediately while
    // retaining display devices until the replacement read finishes.
    rig.list.requestRefresh()
    #expect(rig.list.snapshotState.freshness == .stale)
    #expect(rig.list.availableInputDevices.map(\.uid) == ["usb-1"])
    #expect(await rig.events.next("read-2"))

    rig.reader.open(2)
    #expect(await rig.events.next("finished-applied", occurrence: 2))
    #expect(rig.list.snapshotState.freshness == .current)
    #expect(rig.list.availableInputDevices.map(\.uid) == ["usb-2"])
  }

  @Test(
    "ServiceRestarted clears snapshot and availableInputDevices immediately, supersedes parked read, and drains pendingRefresh"
  )
  func serviceRestartedSupersedesParkedReadAndDrainsPending() async {
    let rig = Rig([
      .init(snapshot: Self.snapshot([Self.device(1, "usb-1")]), gated: false),
      .init(snapshot: Self.snapshot([Self.device(99, "stale-pre-restart")]), gated: true),
      .init(snapshot: Self.snapshot([Self.device(2, "post-restart")]), gated: false),
    ])
    defer { rig.finish() }
    rig.list.requestRefresh()
    #expect(await rig.events.next("finished-applied"))
    #expect(rig.list.snapshotState.freshness == .current)

    // Park read-2 in flight, then simulate coreaudiod restart.
    rig.list.requestRefresh()
    #expect(await rig.events.next("read-2"))
    rig.list.handleAudioServiceRestarted()
    #expect(rig.list.snapshot == nil)
    #expect(rig.list.availableInputDevices.isEmpty)
    #expect(rig.list.snapshotState.freshness == .missing)

    // Releasing the parked pre-restart read emits `.superseded`, does NOT overwrite the cleared
    // state, clears `inFlight`, and immediately runs read-3.
    rig.reader.open(2)
    #expect(await rig.events.next("finished-superseded"))
    #expect(await rig.events.next("read-3"))
    #expect(await rig.events.next("finished-applied", occurrence: 2))
    #expect(rig.list.snapshotState.freshness == .current)
    #expect(rig.list.availableInputDevices.map(\.uid) == ["post-restart"])
  }

  @Test("System wake marks snapshot stale without clearing display list and supersedes parked read")
  func systemWakeMarksStaleAndSupersedesParkedRead() async {
    let rig = Rig([
      .init(snapshot: Self.snapshot([Self.device(1, "usb-1")]), gated: false),
      .init(snapshot: Self.snapshot([Self.device(99, "pre-wake")]), gated: true),
      .init(snapshot: Self.snapshot([Self.device(2, "post-wake")]), gated: false),
    ])
    defer { rig.finish() }
    rig.list.requestRefresh()
    #expect(await rig.events.next("finished-applied"))

    rig.list.requestRefresh()
    #expect(await rig.events.next("read-2"))
    rig.list.reconcileAfterSystemWake()
    #expect(rig.list.snapshotState.freshness == .stale)
    #expect(rig.list.availableInputDevices.map(\.uid) == ["usb-1"], "display list stays visible")

    rig.reader.open(2)
    #expect(await rig.events.next("finished-superseded"))
    #expect(await rig.events.next("read-3"))
    #expect(await rig.events.next("finished-applied", occurrence: 2))
    #expect(rig.list.snapshotState.freshness == .current)
    #expect(rig.list.availableInputDevices.map(\.uid) == ["post-wake"])
  }

  @Test(
    "Device change during off-main listener registration gap: pre-registration read stays display-only until post-registration refresh succeeds"
  )
  func deviceChangeDuringListenerRegistrationGapIsCaptured() async {
    let events = Events()
    let addQueue = DispatchQueue(label: "test.device-list.listener-gap")
    let releaseAdd = DispatchSemaphore(value: 0)
    let gateExpired = OSAllocatedUnfairLock(initialState: false)
    let addCalls = OSAllocatedUnfairLock(initialState: 0)
    defer {
      releaseAdd.signal()
      releaseAdd.signal()
    }

    let currentDevice = OSAllocatedUnfairLock(initialState: Self.device(1, "old-before-add"))
    let native = AudioDeviceMonitor.NativeListeners(
      add: { _, _, _ in
        let call = addCalls.withLock { count -> Int in
          count += 1
          return count
        }
        if call == 1 || call == 4 {
          events.send("add-entered")
          // deadline-fallback: releases a broken fixture; this is not a latency assertion.
          if releaseAdd.wait(timeout: .now() + 5) == .timedOut {
            gateExpired.withLock { $0 = true }
          }
        }
        return noErr
      },
      remove: { _, _, _ in noErr })

    let lane = CoreAudioQueryLane(label: "test.device-list.gap")
    let reconciled = OSAllocatedUnfairLock(initialState: [[String]]())
    let list = AudioDeviceList(
      lane: lane, choices: MicrophoneChoiceOwner(lane: lane),
      read: {
        let dev = currentDevice.withLock { $0 }
        events.send("read-\(dev.uid ?? "")")
        return Self.snapshot([dev])
      },
      outputTelemetryLane: CoreAudioQueryLane(label: "test.device-list.gap.output"),
      readOutputTelemetry: { .unknown },
      startReading: true,
      monitorFactory: {
        onDevicesChanged, onOutputDevicesChanged, onListenersRegistered, onOutputListenersRegistered in
        AudioDeviceMonitor(
          listenerQueue: addQueue, outputListenerQueue: addQueue, native: native,
          onDevicesChanged: onDevicesChanged, onOutputDevicesChanged: onOutputDevicesChanged,
          onListenersRegistered: { epoch in
            events.send("registered-\(epoch)")
            onListenersRegistered(epoch)
          },
          onOutputListenersRegistered: onOutputListenersRegistered)
      })
    list.onReadFinished = { result in events.send("finished-\(result)") }
    list.onDevicesChanged = { devices in
      reconciled.withLock { $0.append(devices.map(\.uid)) }
      events.send("reconciled")
    }
    #expect(await events.next("add-entered"))
    #expect(await events.next("finished-applied"))
    #expect(list.availableInputDevices.map(\.uid) == ["old-before-add"])
    #expect(list.snapshotState.freshness == .stale && list.snapshot == nil)
    #expect(reconciled.withLock { $0 }.isEmpty)
    currentDevice.withLock { $0 = Self.device(2, "changed-during-gap") }
    releaseAdd.signal()
    #expect(await events.next("registered-1"))
    #expect(await events.next("finished-applied", occurrence: 2))
    #expect(list.snapshotState.freshness == .current && list.snapshot != nil)
    #expect(list.availableInputDevices.map(\.uid) == ["changed-during-gap"])
    #expect(reconciled.withLock { $0 } == [["changed-during-gap"]])
    currentDevice.withLock { $0 = Self.device(3, "old-after-restart") }
    list.handleAudioServiceRestarted()
    #expect(await events.next("add-entered", occurrence: 2))
    #expect(await events.next("finished-applied", occurrence: 3))
    #expect(list.snapshotState.freshness == .stale && list.snapshot == nil)
    #expect(list.availableInputDevices.map(\.uid) == ["old-after-restart"])
    currentDevice.withLock { $0 = Self.device(4, "changed-during-restart-gap") }
    releaseAdd.signal()
    #expect(await events.next("registered-2"))
    #expect(await events.next("finished-applied", occurrence: 4))
    #expect(list.snapshotState.freshness == .current && list.snapshot != nil)
    #expect(list.availableInputDevices.map(\.uid) == ["changed-during-restart-gap"])
    #expect(reconciled.withLock { $0 } == [["changed-during-gap"], ["changed-during-restart-gap"]])
    #expect(gateExpired.withLock { $0 } == false)
  }

  @Test(
    "Failed default-output listener still publishes current inputs and reconciles mics while holding output unknown until output listener recovers"
  )
  func failedListenerAddRecoversViaBoundedRetryAndWake() async {
    let events = Events()
    let listenerQueue = DispatchQueue(label: "test.device-list.failed-add")
    let failDefaultOutput = OSAllocatedUnfairLock(initialState: true)
    let removedSelectors = OSAllocatedUnfairLock(initialState: [AudioObjectPropertySelector]())
    let pendingRetries = OSAllocatedUnfairLock(initialState: [@Sendable () -> Void]())
    let currentDevice = OSAllocatedUnfairLock(initialState: Self.device(1, "input-ready-mic"))

    let native = AudioDeviceMonitor.NativeListeners(
      add: { selector, _, _ in
        if selector == kAudioHardwarePropertyDefaultOutputDevice, failDefaultOutput.withLock({ $0 }) {
          events.send("default-output-add-failed")
          return OSStatus(kAudioHardwareUnspecifiedError)
        }
        return noErr
      },
      remove: { selector, _, _ in
        removedSelectors.withLock { $0.append(selector) }
        return noErr
      })

    let lane = CoreAudioQueryLane(label: "test.device-list.failed-add")
    let reconciled = OSAllocatedUnfairLock(initialState: [[String]]())
    let list = AudioDeviceList(
      lane: lane, choices: MicrophoneChoiceOwner(lane: lane),
      read: { Self.snapshot([currentDevice.withLock { $0 }]) },
      outputTelemetryLane: CoreAudioQueryLane(label: "test.device-list.failed-add.output"),
      readOutputTelemetry: {
        .init(defaultOutputDeviceID: 4, defaultOutputDeviceTransport: kAudioDeviceTransportTypeBluetooth)
      },
      startReading: true,
      monitorFactory: {
        onDevicesChanged, onOutputDevicesChanged, onListenersRegistered, onOutputListenersRegistered in
        AudioDeviceMonitor(
          listenerQueue: listenerQueue, native: native, retryDelays: [.milliseconds(250)],
          scheduleRetry: { _, work in
            pendingRetries.withLock { $0.append(work) }
            events.send("retry-scheduled")
          },
          onDevicesChanged: onDevicesChanged, onOutputDevicesChanged: onOutputDevicesChanged,
          onListenersRegistered: { epoch in
            events.send("input-registered-\(epoch)")
            onListenersRegistered(epoch)
          },
          onOutputListenersRegistered: { epoch in
            events.send("output-registered-\(epoch)")
            onOutputListenersRegistered(epoch)
          })
      })
    list.onSnapshotApplied = {
      events.send("applied")
      if list.snapshot?.defaultOutputBluetoothState == .bluetooth {
        events.send("output-bluetooth")
      }
    }
    list.onReadFinished = { result in events.send("finished-\(result)") }
    list.onDevicesChanged = { devices in
      reconciled.withLock { $0.append(devices.map(\.uid)) }
      events.send("reconciled")
    }

    let drainRetries: () -> Void = {
      let work = pendingRetries.withLock { items -> [@Sendable () -> Void] in
        defer { items = [] }
        return items
      }
      for fn in work { fn() }
    }
    #expect(await events.next("default-output-add-failed"))
    #expect(await events.next("input-registered-1"))
    #expect(await events.next("retry-scheduled"))
    #expect(await events.next("reconciled"))
    #expect(list.snapshotState.freshness == .current && list.availableInputDevices.map(\.uid) == ["input-ready-mic"])
    #expect(list.snapshot?.defaultOutputBluetoothState == .unknown)
    #expect(reconciled.withLock { $0 } == [["input-ready-mic"]])
    failDefaultOutput.withLock { $0 = false }
    drainRetries()
    #expect(await events.next("output-registered-1"))
    #expect(await events.next("output-bluetooth"))
    #expect(list.snapshot?.defaultOutputBluetoothState == .bluetooth)
    #expect(removedSelectors.withLock { $0 }.isEmpty)
    failDefaultOutput.withLock { $0 = true }
    currentDevice.withLock { $0 = Self.device(2, "post-restart-mic") }
    list.handleAudioServiceRestarted()
    #expect(await events.next("input-registered-2"))
    #expect(await events.next("retry-scheduled", occurrence: 2))
    #expect(await events.next("reconciled", occurrence: 2))
    #expect(list.snapshotState.freshness == .current && list.snapshot?.defaultOutputBluetoothState == .unknown)
    #expect(
      removedSelectors.withLock { $0 } == [
        kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice,
        kAudioHardwarePropertyDefaultOutputDevice,
      ])
    drainRetries()
    #expect(await events.next("default-output-add-failed", occurrence: 3))
    failDefaultOutput.withLock { $0 = false }
    list.reconcileAfterSystemWake()
    #expect(await events.next("output-registered-2"))
    #expect(await events.next("output-bluetooth", occurrence: 2))
    #expect(list.snapshotState.freshness == .current && list.snapshot?.defaultOutputBluetoothState == .bluetooth)
    #expect(removedSelectors.withLock { $0 }.count == 3)
  }

  @Test("Hung output telemetry publishes current input inventory as unknown output and leaves the input lane free")
  func hungOutputTelemetryLeavesInputInventoryAndChoiceLaneUnblocked() async {
    let events = Events()
    let outputDeadlines = ManualDeadlines(events: events)
    let inputLane = CoreAudioQueryLane(label: "test.device-list.input-isolated")
    let outputLane = CoreAudioQueryLane(
      label: "test.device-list.output-hung",
      scheduleDeadline: { outputDeadlines.schedule($0, $1) },
      now: { ContinuousClock.now })
    let outputGate = DispatchSemaphore(value: 0)
    defer { outputGate.signal() }
    let outputCall = OSAllocatedUnfairLock(initialState: 0)
    let list = AudioDeviceList(
      lane: inputLane, choices: MicrophoneChoiceOwner(lane: inputLane),
      read: { Self.snapshot([Self.device(1, "usb-1")]) },
      outputTelemetryLane: outputLane,
      readOutputTelemetry: {
        let n = outputCall.withLock { c -> Int in
          c += 1
          return c
        }
        events.send("output-read-\(n)")
        if n == 1 { _ = outputGate.wait(timeout: .now() + 10) }
        return .init(defaultOutputDeviceID: 4, defaultOutputDeviceTransport: kAudioDeviceTransportTypeBluetooth)
      },
      startReading: false)
    list.onReadFinished = { events.send("finished-\($0)") }
    list.onSnapshotApplied = { events.send("applied") }
    list.requestRefresh()
    #expect(await events.next("finished-applied"))
    #expect(await events.next("output-read-1"))
    #expect(await events.next("deadline-registered"))
    outputDeadlines.fireAll()
    #expect(list.snapshotState.freshness == .current)
    #expect(list.availableInputDevices.map(\.uid) == ["usb-1"])
    #expect(list.snapshot?.defaultOutputBluetoothState == .unknown)
    let choiceOutcome = await inputLane.bounded("choice_validation") { true }
    guard case .value(true) = choiceOutcome else {
      Issue.record("expected input lane to stay unblocked while output telemetry is hung")
      return
    }
    outputGate.signal()
    #expect(await events.next("output-read-2"))
    #expect(await events.next("applied", occurrence: 2))
    #expect(list.snapshot?.defaultOutputBluetoothState == .bluetooth)
  }

  @Test("Blocked default-output listener Add still publishes current inputs, and speaker change refreshes output without touching input lane")
  func blockedOutputAddAndOutputOnlyRefreshLeaveInputsCurrent() async throws {
    let events = Events()
    let inputQueue = DispatchQueue(label: "test.device-list.blocked-output.input")
    let outputQueue = DispatchQueue(label: "test.device-list.blocked-output.output")
    let releaseOutputAdd = DispatchSemaphore(value: 0)
    defer { releaseOutputAdd.signal() }
    struct BlockBox: @unchecked Sendable { let block: AudioDeviceMonitor.ListenerBlock }
    let outputBlock = OSAllocatedUnfairLock<BlockBox?>(initialState: nil)
    let inputReads = OSAllocatedUnfairLock(initialState: 0)
    let outputTransport = OSAllocatedUnfairLock(initialState: kAudioDeviceTransportTypeBuiltIn)

    let native = AudioDeviceMonitor.NativeListeners(
      add: { selector, _, block in
        if selector == kAudioHardwarePropertyDefaultOutputDevice {
          let box = BlockBox(block: block)
          outputBlock.withLock { $0 = box }
          events.send("output-add-blocked")
          _ = releaseOutputAdd.wait(timeout: .now() + 5)  // deadline-fallback: released by test
        }
        return noErr
      },
      remove: { _, _, _ in noErr })

    let lane = CoreAudioQueryLane(label: "test.device-list.blocked-output.lane")
    let failFirstOutputRead = OSAllocatedUnfairLock(initialState: true)
    var pendingOutputRetries: [@MainActor () -> Void] = []
    let list = AudioDeviceList(
      lane: lane, choices: MicrophoneChoiceOwner(lane: lane),
      read: {
        inputReads.withLock { $0 += 1 }
        return Self.snapshot([Self.device(1, "usb-1")])
      },
      outputTelemetryLane: CoreAudioQueryLane(label: "test.device-list.blocked-output.telemetry"),
      readOutputTelemetry: {
        let shouldFail = failFirstOutputRead.withLock { flag in
          let current = flag
          flag = false
          return current
        }
        if shouldFail { return .unknown }
        return .init(
          defaultOutputDeviceID: 4, defaultOutputDeviceTransport: outputTransport.withLock { $0 })
      },
      listReadRetryDelays: [.milliseconds(10), .milliseconds(20)],
      scheduleListReadRetry: { _, work in
        pendingOutputRetries.append(work)
        events.send("output-retry-scheduled")
      },
      startReading: true,
      monitorFactory: {
        onDevicesChanged, onOutputDevicesChanged, onListenersRegistered, onOutputListenersRegistered in
        AudioDeviceMonitor(
          listenerQueue: inputQueue, outputListenerQueue: outputQueue, native: native,
          onDevicesChanged: onDevicesChanged, onOutputDevicesChanged: onOutputDevicesChanged,
          onListenersRegistered: onListenersRegistered,
          onOutputListenersRegistered: { epoch in
            events.send("output-ready")
            onOutputListenersRegistered(epoch)
          })
      })
    list.onDevicesChanged = { _ in events.send("reconciled") }
    list.onSnapshotApplied = {
      if list.snapshot?.defaultOutputBluetoothState == .nonBluetooth { events.send("output-builtin") }
      if list.snapshot?.defaultOutputBluetoothState == .bluetooth { events.send("output-bt") }
    }
    #expect(await events.next("output-add-blocked"))
    #expect(await events.next("reconciled"))
    #expect(list.snapshotState.freshness == .current && list.snapshot?.defaultOutputBluetoothState == .unknown)
    let readsBeforeSpeakerSwitch = inputReads.withLock { $0 }
    releaseOutputAdd.signal()
    #expect(await events.next("output-ready"))
    // Transient incomplete output read schedules bounded retry without marking input stale.
    #expect(await events.next("output-retry-scheduled"))
    #expect(list.snapshotState.freshness == .current && pendingOutputRetries.count == 1)
    let retries = pendingOutputRetries
    pendingOutputRetries = []
    for retry in retries { retry() }
    #expect(await events.next("output-builtin"))
    outputTransport.withLock { $0 = kAudioDeviceTransportTypeBluetooth }
    let box = try #require(outputBlock.withLock { $0 })
    outputQueue.async {
      var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
      box.block(1, &addr)
    }
    #expect(await events.next("output-bt"))
    #expect(list.snapshotState.freshness == .current && list.snapshot?.defaultOutputBluetoothState == .bluetooth)
    #expect(inputReads.withLock { $0 } == readsBeforeSpeakerSwitch, "output change must not run input lane read")
  }

  @Test("Transient listReadFailed keeps previous display list stale and recovers via bounded retry without another device event")
  func transientListReadFailureRecoversViaBoundedRetry() async {
    let rig = Rig([
      .init(snapshot: Self.snapshot([Self.device(1, "usb-1")]), gated: false),
      .init(snapshot: Self.snapshot([], listRead: false, channelsComplete: false), gated: false),
      .init(snapshot: Self.snapshot([], listRead: false, channelsComplete: false), gated: false),
      .init(snapshot: Self.snapshot([Self.device(2, "usb-2")]), gated: false),
      .init(snapshot: Self.snapshot([], listRead: false, channelsComplete: false), gated: false),
      .init(snapshot: Self.snapshot([], listRead: false, channelsComplete: false), gated: false),
      .init(snapshot: Self.snapshot([], listRead: false, channelsComplete: false), gated: false),
    ])
    defer { rig.finish() }
    rig.list.requestRefresh()
    #expect(await rig.events.next("finished-applied"))
    rig.list.requestRefresh()
    #expect(await rig.events.next("finished-listReadFailed"))
    #expect(await rig.events.next("list-retry-scheduled"))
    #expect(rig.list.snapshotState.freshness == .stale && rig.list.availableInputDevices.map(\.uid) == ["usb-1"])
    #expect(rig.drainListReadRetries() == 1)
    #expect(await rig.events.next("finished-listReadFailed", occurrence: 2))
    #expect(await rig.events.next("list-retry-scheduled", occurrence: 2))
    #expect(rig.drainListReadRetries() == 1)
    #expect(await rig.events.next("finished-applied", occurrence: 2))
    #expect(rig.list.snapshotState.freshness == .current && rig.list.availableInputDevices.map(\.uid) == ["usb-2"])
    #expect(rig.reconciled.withLock { $0 } == [["usb-1"], ["usb-2"]])
    // Retry budget is reset on success and strictly bounded to 2 retries when failures persist.
    rig.list.requestRefresh()
    #expect(await rig.events.next("finished-listReadFailed", occurrence: 3))
    #expect(rig.drainListReadRetries() == 1)
    #expect(await rig.events.next("finished-listReadFailed", occurrence: 4))
    #expect(rig.drainListReadRetries() == 1)
    #expect(await rig.events.next("finished-listReadFailed", occurrence: 5))
    #expect(rig.drainListReadRetries() == 0, "retry budget must stop after configured delays")
  }
}
