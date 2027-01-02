#if DEBUG
  import CoreAudio
  import EnviousWisprCore
  import Foundation
  import Testing
  import os

  @testable import EnviousWisprAudio

  /// The real format session and audio-unit lane run against a fake two-way
  /// device. None of these tests can read or write a system audio property.
  @Suite("Bluetooth dictation ownership #5416", .tags(.productOutcome))
  @MainActor
  struct BluetoothFormatSessionTests {
    typealias Session = BluetoothFormatSession
    typealias Log = AudioUnitLaneTests.Log
    typealias Gate = AudioUnitLaneTests.Gate

    final class Device: BluetoothFormatObservation {
      struct State {
        var events = 0
        var sawNotice = false
        var loseReadAt: Int?
        var invalid = false
        var pending = false
        var activity = Session.Snapshot.Activity.idle
        var recording = false
        var verified: AudioObjectID?
        var validation = ""
        var changed: (@Sendable () -> Void)?
        var beforeReturn: Gate?
        var afterEntry: Gate?
        var afterReturn: Gate?
        var reject = false
        var changeDespiteFailure = false
        var uid = "test"
        var blindReads = 0
        /// The headset is in its case. Its number stays the same when it comes back.
        var gone = false
        var failedHandleReads = 0
        var playing = false
        var low = false
        var entry = true
        /// No two-way mode: 16 kHz call sound, and a rate command instead of a format command.
        var ordinary = false
        var musicHz: Double? = 44_100
        var ownPlaying = false
        var voiceChanged = false
        // Another app opens the microphone when we ask for the music sound.
        var callDuringReturn = false
        /// Core Audio can still show our mic for a moment after it closed.
        var lateReads = 0
        /// The change arrives, but another client keeps the observer from proving it.
        var unclearEntry = false
        /// macOS accepts the change and the headset answers much later.
        var lateEntry = false
      }
      let state = OSAllocatedUnfairLock(initialState: State())
      let log = Log()
      var invalidated: Bool { state.withLock { $0.invalid } }
      var profileEvents: Int {
        state.withLock { $0.loseReadAt == $0.events ? $0.events - 1 : $0.events }
      }
      var sawProfileNotice: Bool { state.withLock { $0.sawNotice } }
      var voiceChanged: Bool { state.withLock { $0.voiceChanged } }
      var pendingActivity: Bool { state.withLock { $0.pending } }
      func beginCommand(profileEvents expected: Int) -> Bool {
        state.withLock {
          guard !$0.invalid && !$0.pending && $0.events == expected else { return false }
          $0.sawNotice = false
          return true
        }
      }
      func confirmChange(profileEvents goal: Int) -> Bool {
        state.withLock { !$0.invalid && !$0.pending && $0.events == goal }
      }
      func stop() {}

      /// Each observation ends on its own. A later one starts from fresh readings.
      final class Watch: BluetoothFormatObservation {
        let device: Device
        let stopped = OSAllocatedUnfairLock(initialState: false)
        init(_ device: Device, _ changed: @escaping @Sendable () -> Void) {
          self.device = device
          device.state.withLock {
            $0.invalid = false
            // A new observer reads the mode itself. It cannot miss an older notice.
            if $0.events > 0 { $0.loseReadAt = nil }
            $0.changed = { [stopped] in if !stopped.withLock({ $0 }) { changed() } }
          }
        }
        var invalidated: Bool { stopped.withLock { $0 } || device.invalidated }
        var profileEvents: Int { device.profileEvents }
        var sawProfileNotice: Bool { device.sawProfileNotice }
        var voiceChanged: Bool { device.voiceChanged }
        var pendingActivity: Bool { device.pendingActivity }
        func beginCommand(profileEvents: Int) -> Bool {
          !invalidated && device.beginCommand(profileEvents: profileEvents)
        }
        func confirmChange(profileEvents: Int) -> Bool {
          !invalidated && device.confirmChange(profileEvents: profileEvents)
        }
        func stop() { stopped.withLock { $0 = true } }
        func setVerifiedStandby(_ local: AudioObjectID?) { device.setVerifiedStandby(local) }
      }
      func setVerifiedStandby(_ local: AudioObjectID?) {
        let event = state.withLock {
          $0.verified = local
          return $0.validation.isEmpty && $0.recording ? "verified during take" : $0.validation
        }
        if local == 17 && !event.isEmpty { log.add(event) }
      }

      func read(_ input: UInt32) -> Session.Snapshot {
        let s = state.withLock { s in
          defer {
            s.beforeReturn = nil
            s.lateReads = max(0, s.lateReads - 1)
          }
          var now = s
          if s.lateReads > 0 { now.activity = .own }
          return now
        }
        if let gate = s.beforeReturn {
          log.add("checking")
          gate.block()
        }
        if s.activity == .foreign { log.add("read foreign") }
        let music = s.events != 1
        return Session.Snapshot(
          input: input, output: 8, inputUID: s.uid + ":input", outputUID: s.uid + ":output",
          mode: music ? .music : .call, kind: s.ordinary ? .ordinary : .twoWay,
          musicHz: s.ordinary ? s.musicHz : nil,
          inputHz: s.ordinary ? 16_000 : music || s.low ? 24_000 : 48_000,
          outputHz: s.ordinary && !music ? 16_000 : 48_000, stereo: !s.ordinary || music,
          entry: music && s.entry && !s.ordinary, activity: s.activity, muted: false,
          left: music ? 0.45 : nil, right: music ? 0.45 : nil, master: music ? nil : 0.44)
      }

      func send(_ output: UInt32, _ entering: Bool, rate: Double? = nil) -> Int32 {
        log.add(
          rate.map { "write-rate-\(Int($0))" } ?? (entering ? "write-format-1" : "write-format-0"))
        let s = state.withLock { $0 }
        guard output == 8, !s.reject else { return -1 }
        if entering { s.afterEntry?.block() } else { s.afterReturn?.block() }
        state.withLock {
          guard !$0.callDuringReturn else {
            $0.activity = .foreign
            return
          }
          if entering && $0.lateEntry { return }
          if entering && $0.unclearEntry { $0.invalid = true }
          $0.events += 1
          $0.sawNotice = true
          if $0.loseReadAt == $0.events { $0.invalid = true }
        }
        return s.changeDespiteFailure ? -1 : 0
      }
    }

    @MainActor final class Rig {
      let lane = AudioUnitLane(label: "test.headset")
      let device = Device()
      var session: Session { lane.bluetoothFormat }
      var log: Log { device.log }
      var busy = false
      var release: (@Sendable () -> Bool)?
      let target = Session.Target(input: 7, uid: "test:input", followsDefault: true)

      init() {
        let d = device
        session.onStageForTesting = { d.log.add($0) }
        session.enrolled = [target.uid]
        session.install(
          speakers: .init(
            reserve: { [weak self] _, _, revoke in
              guard let self, !busy else {
                d.log.add("busy")
                return false
              }
              release = revoke
              return true
            },
            finish: { [weak self] _ in
              self?.release = nil
              d.log.add("reservation ended")
            },
            manage: { uid in d.log.add(uid == nil ? "music" : "managed") }),
          hardware: .init(
            sample: { input in
              let blind = d.state.withLock { state in
                defer { state.blindReads = max(0, state.blindReads - 1) }
                return state.gone || state.blindReads > 0
              }
              if blind { return nil }
              let pair = d.read(input)
              let s = d.state.withLock { $0 }
              let own = pair.activity == .own
              var processes: [UInt32: HeadsetClients.Process] = [:]
              if own {
                processes[17] = .init(
                  running: true, recording: s.recording, playing: s.ownPlaying,
                  inputs: [input], outputs: s.ownPlaying ? [pair.output] : [])
              }
              if s.playing {
                processes[50] = .init(
                  running: true, recording: false, playing: true, inputs: [], outputs: [pair.output]
                )
              }
              return (
                pair,
                HeadsetClients(
                  input: input, output: pair.output, running: own, local: own ? 17 : nil,
                  processes: processes)
              )
            },
            observe: { _, callback in Device.Watch(d, callback) },
            request: { d.send($0, $1) }, restore: { d.send($0, false, rate: $1) },
            gone: { _ in d.state.withLock { $0.gone } }))
      }

      func enter(pending: Bool = false) async throws -> Session.Claim {
        let permission = RevocableStartPermission()
        session.speakerStarted(permission.speakerID.uuidString, permission: permission)
        let claim = try #require(session.register(permission))
        let result = await session.admit(claim, target: target, deadline: .now + .seconds(5))
        try #require(result == .ready)
        try #require(log.count("managed") == 1)
        session.speakerStarted("take", permission: permission)
        if !pending { session.speakerHandedOff("take") }
        claim.allocated(42)
        return claim
      }

      /// One complete dictation that starts from music.
      func press(_ take: String, returns: Bool) async throws {
        let d = device
        d.state.withLock { $0.events = 0 }
        session.onStageForTesting = { d.log.add("\(take): \($0)") }
        let permission = RevocableStartPermission()
        session.speakerStarted(take, permission: permission)
        let claim = try #require(session.register(permission))
        let result = await session.admit(claim, target: target, deadline: .now + .seconds(5))
        try #require(result == .ready)
        session.speakerHandedOff(take)
        claim.allocated(42)
        claim.retired(42, safe: true)
        try #require(
          await log.waitFor("\(take): " + (returns ? "return confirmed" : "claim ended")))
      }
    }

    @Test(
      "A press never changes the sound of a headset that is off or blocked",
      arguments: ["off", "another headset is on", "blocked"])
    func headsetWithoutTheMode(_ why: String) async throws {
      let rig = Rig()
      if why != "blocked" { rig.session.enrolled = why == "off" ? [] : ["other:input"] }
      rig.device.state.withLock { $0.entry = why != "blocked" }
      try await rig.press("take", returns: false)
      #expect(rig.log.count("write-format") == 0 && rig.log.count("managed") == 0)
    }

    @Test(
      "A headset that got the lower quality during music is not tried again until it is quiet",
      arguments: ["press", "preparation", "ready first"])
    func waitForQuiet(_ start: String) async throws {
      let rig = Rig()
      var rows: [String: FastBluetoothTally] = [:]
      rig.session.onTakeStarted = {
        rows[$0] = $1
        return true
      }
      rig.device.state.withLock {
        $0.playing = true
        $0.low = start != "ready first"
      }
      if start == "press" {
        try await rig.press("first", returns: true)
        #expect(rows["first"] == .init(headset: rig.target.uid, switches: 1, start: .lowRate))
      } else {
        rig.startStandby()
        if start == "ready first" {
          try #require(await rig.log.waitFor("available"))
          let notify = rig.device.state.withLock { state in
            state.low = true
            return state.changed
          }
          notify?()
        }
        try #require(await rig.log.waitFor("return confirmed"))
        rig.session.updateStandby(for: nil, mayStart: false)
      }
      #expect(rig.log.count("write-format-1") == 1 && rig.log.count("write-format-0") == 1)
      try await rig.press("during music", returns: false)
      #expect(rig.log.count("write-format-1") == 1)
      let row = try #require(rows["during music"])
      #expect(row.start == .waitForQuiet && row.giveBack == .restored)
      rig.device.state.withLock {
        $0.playing = false
        $0.low = false
      }
      try await rig.press("quiet", returns: true)
      #expect(rig.log.count("write-format-1") == 2 && rig.log.count("write-format-0") == 2)
    }

    @Test(
      "A registered press can enter. Wait for both the actual close and speaker handoff",
      arguments: [true, false])
    func twoCompletions(physicalFirst: Bool) async throws {
      let rig = Rig()
      let claim = try await rig.enter(pending: true)
      if physicalFirst {
        claim.retired(42, safe: true)
        try #require(await rig.log.waitFor("claim ended"))
        #expect(rig.log.count("write-format-0") == 0)
        rig.session.speakerHandedOff("take")
      } else {
        rig.session.speakerHandedOff("take")
        #expect(rig.log.count("write-format-0") == 0)
        rig.busy = true
        claim.retired(42, safe: true)
        try #require(await rig.log.waitFor("busy"))
        #expect(rig.log.count("write-format-0") == 0)
        rig.busy = false
        rig.session.speakerChanged()
      }
      try #require(await rig.log.waitFor("music"))
      rig.session.speakerChanged()
      #expect(rig.log.count("write-format-0") == 1)
      #expect(rig.release == nil)
    }

    @Test(
      "Loss of authority never resets a live device",
      arguments: ["failed-stop", "stale-generation", "foreign", "reconnect", "extra-transition"])
    func rejectUnsafeClose(_ cause: String) async throws {
      let rig = Rig()
      let claim = try await rig.enter()
      rig.device.state.withLock { state in
        switch cause {
        case "foreign": state.activity = .foreign
        case "reconnect":
          state.invalid = true
          state.uid = "other"
        case "extra-transition": state.events = 3
        default: break
        }
      }
      claim.retired(cause == "stale-generation" ? 41 : 42, safe: cause != "failed-stop")
      try #require(await rig.log.waitFor("music"))
      #expect(rig.log.count("write-format-0") == 0)
    }

    @Test("Sleep discards only the old interval. A new press checks its own music baseline")
    func freshAfterSleep() async throws {
      let rig = Rig()
      let warm = try await rig.enter()
      rig.session.invalidate()
      warm.retired(42, safe: true)
      try #require(await rig.log.waitFor("claim ended"))
      #expect(rig.log.count("write-format-0") == 0)
      rig.device.state.withLock { $0.events = 0 }  // New idle music baseline after wake.
      let permission = RevocableStartPermission()
      rig.session.speakerStarted("fresh", permission: permission)
      let next = try #require(rig.session.register(permission))
      let result = await rig.session.admit(next, target: rig.target, deadline: .now + .seconds(5))
      #expect(result == .ready)
      #expect(rig.log.count("write-format-1") == 2)
      next.allocated(43)
      rig.session.speakerHandedOff("fresh")
      next.retired(43, safe: true)
      try #require(await rig.log.waitFor("return confirmed"))
      #expect(rig.log.count("write-format-0") == 1)
    }

    @Test("Sleep while entry is submitted keeps the fence without inheriting a return")
    func disownIssuedEntry() async throws {
      let rig = Rig()
      let gate = Gate()
      defer { gate.open() }
      rig.device.state.withLock { $0.afterEntry = gate }
      let permission = RevocableStartPermission()
      rig.session.speakerStarted("test", permission: permission)
      let claim = try #require(rig.session.register(permission))
      let job = Task { @MainActor in
        await rig.session.admit(claim, target: rig.target, deadline: .now + .seconds(5))
      }
      try #require(await rig.log.waitFor("write-format-1"))
      rig.session.invalidate()
      #expect(await job.value == .cancelled)
      let other = try #require(rig.session.register(nil))
      #expect(other.conflict == 7 && other.offers.isEmpty)
      let waiting = Task { @MainActor in
        await rig.session.admit(other, target: rig.target, deadline: .now + .seconds(5))
      }
      gate.open()
      #expect(await waiting.value == .ready)
      #expect(rig.release == nil)
      #expect(rig.log.count("managed") == 0)
      #expect(rig.log.count("write-format-0") == 0)
    }

    @Test(
      "Meeting or quit wins against a prepared, unissued return",
      arguments: [true, false])
    func withdrawWhileChecking(quit: Bool) async throws {
      let rig = Rig()
      let claim = try await rig.enter()
      let gate = Gate()
      defer { gate.open() }
      rig.device.state.withLock { $0.beforeReturn = gate }
      claim.retired(42, safe: true)
      try #require(await rig.log.waitFor("checking"))
      if quit {
        rig.session.closeAdmission()
        rig.session.reopenAdmission()
      } else {
        rig.session.meetingChanged(true)
      }
      gate.open()
      if quit {
        try #require(await rig.log.waitFor("music"))
        #expect(rig.log.count("write-format-0") == 0)
      } else {
        #expect(rig.log.count("write-format-0") == 0)
        rig.session.meetingChanged(false)
        try #require(await rig.log.waitFor("music"))
        #expect(rig.log.count("write-format-0") == 1)
      }
    }

    @Test("Committed return occupies neither lane worker nor slot, but protects the same mic")
    func committedReturn() async throws {
      let rig = Rig()
      let claim = try await rig.enter()
      let gate = Gate()
      defer { gate.open() }
      rig.device.state.withLock { $0.afterReturn = gate }
      claim.retired(42, safe: true)
      try #require(await rig.log.waitFor("write-format-0"))
      #expect(rig.release?() == false)
      let next = try #require(rig.session.register(nil))
      #expect(next.conflict == 7)
      let other = try #require(rig.session.register(nil))
      other.select(9)
      #expect(other.conflict != 9)
      let reentered = Task { @MainActor in
        await rig.session.admit(next, target: rig.target, deadline: .now + .seconds(5))
      }
      guard case .value(17) = await rig.lane.run("other", { 17 }) else {
        Issue.record("The independent mic worker was blocked")
        return
      }
      #expect(rig.lane.activeUnitSlotCountForTesting == 0)
      gate.open()
      #expect(await reentered.value == .ready)
      #expect(rig.log.count("write-format-0") == 1)
    }

    @Test("A release during a committed return cancels the next press before allocation")
    func withdrawWaitingRepeat() async throws {
      let rig = Rig()
      let first = try await rig.enter()
      let gate = Gate()
      defer { gate.open() }
      rig.device.state.withLock { $0.afterReturn = gate }
      first.retired(42, safe: true)
      try #require(await rig.log.waitFor("write-format-0"))
      let permission = RevocableStartPermission()
      rig.session.speakerStarted(permission.speakerID.uuidString, permission: permission)
      let next = try #require(rig.session.register(permission))
      try #require(next.permission === permission && next.offers.isEmpty)
      let waiting = Task { @MainActor in
        await rig.session.admit(next, target: rig.target, deadline: .now + .seconds(2))
      }
      await Task.yield()
      permission.revoke()
      #expect(await waiting.value == .cancelled)
      #expect(rig.log.count("write-format-1") == 1)
      gate.open()
      try #require(await rig.log.waitFor("music"))
    }

    @Test("Refused speaker clearance cancels only an armed silent press", arguments: [true, false])
    func refusedSpeaker(armed: Bool) async throws {
      let rig = Rig()
      rig.busy = true
      if armed { try #require(rig.session.armCancellationTrial()) }
      let permission = RevocableStartPermission()
      rig.session.speakerStarted(permission.speakerID.uuidString, permission: permission)
      let claim = try #require(rig.session.register(permission))
      let result = await rig.session.admit(claim, target: rig.target, deadline: .now + .seconds(5))
      #expect(result == (armed ? .cancelled : .ready))
      #expect(claim.trial == armed)
      #expect(rig.log.count("busy") == 1)
      #expect(rig.log.count("write-format-1") == 0)
    }

    @Test("An unrelated cold open cannot consume an armed cancellation test")
    func trialIgnoresUnrelatedOpen() async throws {
      let rig = Rig()
      try #require(rig.session.armCancellationTrial())
      let unrelated = try #require(rig.session.register(nil))
      let result = await rig.session.admit(
        unrelated, target: rig.target, deadline: .now + .seconds(2))
      #expect(!unrelated.trial && result == .ready)
      #expect(rig.log.count("write-format-1") == 0)
    }

    @Test(
      "One frozen selection and one committed handoff, even on refusal", arguments: [false, true])
    func resumeOnce(rejected: Bool) async throws {
      let rig = Rig()
      let source = HALDeviceInputSource()
      source.lane = rig.lane
      let permission = RevocableStartPermission()
      rig.session.speakerStarted("test", permission: permission)
      source.formatPermission = permission
      let device = rig.device
      device.state.withLock { $0.reject = rejected }
      let native = HALPrepareLifecycleTests.Natives()
      let target = rig.target
      let attempts = HALPrepareLifecycleTests.Attempts()
      source.onInputResolutionAttemptFinalized = { attempts.all.append($0) }
      source.openWorkForTesting = { request in
        if request.resuming == nil {
          device.log.add("selected")
          request.formatClaim?.select(7)
          return .deferred(HALPrepareLifecycleTests.resolution, target)
        }
        let result = HALPrepareLifecycleTests.opened(native)
        if case .opened(let opened) = result {
          let unit = opened.resources
          unit.formatClaim = request.formatClaim
          request.formatClaim?.allocated(unit.generation)
        }
        return result
      }
      let first = try await source.prepare()
      let next = try await source.prepare()
      #expect(first.deviceID == 7 && next.deviceID == 7)
      #expect(attempts.all.count == 1)
      #expect(device.log.count("selected") == 1)
      #expect(device.log.count("write-format-1") == 1)
      #expect(rig.lane.activeUnitSlotCountForTesting == 1)
      rig.session.speakerHandedOff("test")
      source.rebuild()
      try #require(await rig.lane.drainForTesting())
      try #require(await device.log.waitFor(rejected ? "claim ended" : "music"))
      #expect(device.log.count("write-format-0") == (rejected ? 0 : 1))
      #expect(native.disposals == 1)
      #expect(rig.lane.activeUnitSlotCountForTesting == 0)
    }

    @Test("An idle notification during a stale busy read still releases the headset")
    func idleDuringReturnCheck() async throws {
      let rig = Rig()
      let first = try await rig.enter()
      let gate = Gate()
      defer { gate.open() }
      rig.device.state.withLock {
        $0.activity = .own
        $0.beforeReturn = gate
      }
      first.retired(42, safe: true)
      try #require(await rig.log.waitFor("checking"))
      let notify = rig.device.state.withLock { state in
        state.activity = .idle
        return state.changed
      }
      notify?()
      await Task.yield()
      gate.open()
      try #require(await rig.log.waitFor("music"))
      #expect(rig.log.count("write-format-0") == 1)
    }

    @Test("A profile change during a failed entry cannot authorize a return")
    func uncertainOrigin() async throws {
      let rig = Rig()
      let permission = RevocableStartPermission()
      rig.session.speakerStarted("test", permission: permission)
      let claim = try #require(rig.session.register(permission))
      rig.device.state.withLock { $0.changeDespiteFailure = true }
      let result = await rig.session.admit(claim, target: rig.target, deadline: .now + .seconds(5))
      #expect(result == .ready)
      #expect(rig.log.count("managed") == 0)
      #expect(rig.release == nil)
      rig.session.speakerHandedOff("test")
      claim.allocated(42)
      claim.retired(42, safe: true)
      try #require(await rig.log.waitFor("claim ended"))
      #expect(rig.log.count("write-format-0") == 0)
    }

    @Test(
      "One lost notification read cannot strand the next dictation or repeat a command",
      arguments: [1, 2])
    func lostProfileRead(_ step: Int) async throws {
      let rig = Rig()
      rig.device.state.withLock { $0.loseReadAt = step }
      let permission = RevocableStartPermission()
      rig.session.speakerStarted("test", permission: permission)
      let claim = try #require(rig.session.register(permission))
      let result = await rig.session.admit(claim, target: rig.target, deadline: .now + .seconds(2))
      try #require(result == .ready)
      claim.allocated(42)
      rig.session.speakerHandedOff("test")
      claim.retired(42, safe: true)
      try #require(await rig.log.waitFor(step == 1 ? "return confirmed" : "unsettled"))
      try #require(await rig.log.waitFor("music"))
      #expect(rig.log.count("quarantine given up") == 0)
      let next = try #require(rig.session.register(nil))
      #expect(next.conflict == nil)
      #expect(
        await rig.session.admit(next, target: rig.target, deadline: .now + .seconds(2)) == .ready)
      #expect(rig.log.count("write-format-1") == 1)
      #expect(rig.log.count("write-format-0") == 1)
      #expect(rig.release == nil)
    }

    @Test("A fresh bound mic without format permission still prevents an older release")
    func interveningOpen() async throws {
      let rig = Rig()
      let first = try await rig.enter()
      let next = try #require(rig.session.register(nil))
      next.select(7)
      next.allocated(43)
      first.retired(42, safe: true)
      try #require(await rig.log.waitFor("claim ended"))
      #expect(rig.log.count("write-format-0") == 0)
      next.retired(43, safe: true)
      try #require(await rig.log.waitFor("music"))
      #expect(rig.log.count("write-format-0") == 1)
    }

    @Test("Another pending take cannot grant or share a cold press's speaker clearance")
    func differentPendingTake() async throws {
      let rig = Rig()
      rig.session.speakerStarted("other", permission: RevocableStartPermission())
      let current = RevocableStartPermission()
      let claim = try #require(rig.session.register(current))
      let result = await rig.session.admit(claim, target: rig.target, deadline: .now + .seconds(5))
      #expect(result == .ready)
      #expect(rig.log.count("write-format-1") == 0)
    }

    @Test("Release before commitment withdraws the actual offer with no late write")
    func revokeBeforeEntry() async throws {
      let rig = Rig()
      let gate = Gate()
      let permission = RevocableStartPermission()
      rig.session.speakerStarted("test", permission: permission)
      let claim = try #require(rig.session.register(permission))
      rig.device.state.withLock { $0.beforeReturn = gate }
      let job = Task { @MainActor in
        await rig.session.admit(claim, target: rig.target, deadline: .now + .seconds(5))
      }
      defer { gate.open() }
      try #require(await rig.log.waitFor("checking"))
      permission.revoke()
      #expect(await job.value == .cancelled)
      gate.open()
      #expect(permission.isRevoked)
      #expect(rig.log.count("write-format-1") == 0)
    }

    @Test("A cancelled press after verified entry cannot allocate a unit, but still returns")
    func abandonedBeforeAllocation() async throws {
      let rig = Rig()
      try #require(rig.session.armCancellationTrial())
      let source = HALDeviceInputSource()
      source.lane = rig.lane
      let permission = RevocableStartPermission()
      rig.session.speakerStarted(permission.speakerID.uuidString, permission: permission)
      source.formatPermission = permission
      let target = rig.target
      let log = rig.log
      source.openWorkForTesting = { request in
        if request.resuming != nil { log.add("allocated") }
        request.formatClaim?.select(7)
        return .deferred(HALPrepareLifecycleTests.resolution, target)
      }
      let started = Task { try await source.prepare() }
      try #require(await log.waitFor("test awaiting release before allocation"))
      #expect(rig.lane.activeUnitSlotCountForTesting == 0)
      permission.revoke()
      do {
        _ = try await started.value
        Issue.record("A released press must not record")
      } catch is CancellationError {}
      rig.session.speakerHandedOff(permission.speakerID.uuidString)
      try #require(await log.waitFor("music"))
      #expect(log.count("allocated") == 0)
      #expect(log.count("write-format-1") == 1)
      #expect(log.count("write-format-0") == 1)
    }
  }

  extension BluetoothFormatSessionTests.Rig {
    var headset: AudioInputDevice {
      AudioInputDevice(id: target.input, name: "Pair", uid: target.uid, inputChannelCount: 1)
    }

    func startStandby(gate: BluetoothFormatSessionTests.Gate? = nil, stopOK: Bool = true) {
      let d = device
      session.onStandbyChanged = { d.log.add($0 ? "available" : "unavailable") }
      session.installStandbyForTesting { input, uid, permitted in
        guard input == 7, uid == "test:input", permitted() else { return nil }
        d.log.add("native start")
        gate?.block()  // A successful Start can return after revocation.
        d.state.withLock { $0.activity = .own }
        return (
          valid: {
            d.state.withLock { state in
              defer { state.failedHandleReads = max(0, state.failedHandleReads - 1) }
              return state.failedHandleReads == 0
            }
          },
          stop: {
            d.log.add("native stop")
            d.state.withLock { $0.activity = .idle }
            return stopOK
          }
        )
      }
      session.updateStandby(for: headset, mayStart: true)
    }
  }

  extension BluetoothFormatSessionTests {
    @Test("A press during an issued profile change supersedes the old standby intent")
    func pressSupersedesStandby() async throws {
      let rig = Rig()
      let gate = Gate()
      defer { gate.open() }
      rig.device.state.withLock { $0.afterEntry = gate }
      rig.startStandby()
      try #require(await rig.log.waitFor("write-format-1"))
      let permission = RevocableStartPermission()
      rig.session.speakerStarted("take", permission: permission)
      let claim = try #require(rig.session.register(permission))
      try #require(claim.conflict == rig.target.input)
      gate.open()
      let result = await rig.session.admit(claim, target: rig.target, deadline: .now + .seconds(5))
      try #require(result == .ready && rig.log.count("managed") == 1)
      claim.allocated(42)
      rig.session.speakerHandedOff("take")
      claim.retired(42, safe: true)
      try #require(await rig.log.waitFor("claim ended"))
      #expect(gate.didExpire == false)
      // The press came first, but Fast Bluetooth is still on. The next press must not
      // wait for a new wireless connection, so the headset never goes back to music here.
      try #require(await rig.log.waitFor("available"))
      #expect(rig.log.count("native start") == 1 && rig.log.count("write-format-0") == 0)
      rig.session.updateStandby(for: nil, mayStart: false)
      try #require(await rig.log.waitFor("return confirmed"))
      #expect(rig.log.count("write-format-1") == 1 && rig.log.count("write-format-0") == 1)
    }

    @Test(
      "Another app's sound change keeps the connection open and still restores music",
      arguments: ["unexplained", "unreadable", "handle unreadable", "during take"])
    func standbySurvivesOtherApps(_ cause: String) async throws {
      let rig = Rig()
      rig.startStandby()
      try #require(await rig.log.waitFor("available"))
      let claim = cause == "during take" ? try await rig.enter() : nil
      let notify = rig.device.state.withLock { state in
        state.invalid = true
        state.recording = claim != nil
        // More empty readings than one check allows for.
        if cause == "unreadable" { state.blindReads = 12 }
        if cause == "handle unreadable" { state.failedHandleReads = 2 }
        return state.changed
      }
      notify?()
      try #require(await rig.log.waitFor("observation renewed"))
      #expect(rig.log.count("native stop") == 0 && rig.log.count("unavailable") == 0)
      rig.device.state.withLock { $0.recording = false }
      claim?.retired(42, safe: true)
      rig.session.updateStandby(for: nil, mayStart: false)
      try #require(await rig.log.waitFor("return confirmed"))
      #expect(rig.log.count("native start") == 1 && rig.log.count("native stop") == 1)
      #expect(rig.log.count("write-format-1") == 1 && rig.log.count("write-format-0") == 1)
    }

    @Test("A connection that macOS ended is closed and music still comes back")
    func endedConnection() async throws {
      let rig = Rig()
      rig.startStandby()
      try #require(await rig.log.waitFor("available"))
      let notify = rig.device.state.withLock { state in
        state.failedHandleReads = 100
        return state.changed
      }
      notify?()
      try #require(await rig.log.waitFor("return confirmed"))
      #expect(rig.log.count("native stop") == 1 && rig.log.count("native start") == 1)
      #expect(rig.log.count("write-format-0") == 1)
    }

    @Test("A headset left in call mode is prepared again without another switch")
    func adoptCallMode() async throws {
      let rig = Rig()
      rig.device.state.withLock { $0.events = 1 }
      rig.startStandby()
      try #require(await rig.log.waitFor("available"))
      #expect(rig.log.count("write-format-1") == 0 && rig.log.count("native start") == 1)
      // One unreadable moment at the end cannot leave the music in call quality.
      rig.device.state.withLock { $0.blindReads = 1 }
      rig.session.updateStandby(for: nil, mayStart: false)
      try #require(await rig.log.waitFor("return confirmed"))
      #expect(rig.log.count("write-format-0") == 1)
    }

    @Test("Turning the mode off, or a block, closes a ready connection and brings music back")
    func turnedOffWhileReady() async throws {
      let rig = Rig()
      var rows: [FastBluetoothTally] = []
      rig.session.onTakeStarted = {
        rows.append($1)
        return rows.count > 1
      }
      rig.startStandby()
      try #require(await rig.log.waitFor("available"))
      // The first row had no open entry, so its counts stay for the next one.
      for _ in 1...3 { try await rig.enter().retired(42, safe: true) }
      let first = FastBluetoothTally(
        headset: rig.target.uid, ready: true, switches: 1, start: .ready)
      #expect(rows == [first, first, .init(ready: true)])
      rig.session.enrolled = []
      try #require(await rig.log.waitFor("return confirmed"))
      #expect(rig.log.count("native stop") == 1 && rig.log.count("write-format-0") == 1)
      #expect(rig.session.register(RevocableStartPermission())?.offers.isEmpty == true)
    }

    @Test("Call mode with another app on the mic is never taken over")
    func adoptRefusedForCall() async throws {
      let rig = Rig()
      rig.device.state.withLock {
        $0.events = 1
        $0.activity = .foreign
      }
      rig.startStandby()
      try #require(await rig.log.waitFor("read foreign"))
      rig.session.updateStandby(for: nil, mayStart: false)
      #expect(rig.log.count("native start") == 0 && rig.log.count("managed") == 0)
      #expect(rig.log.count("write-format-0") == 0)
    }

    @Test("A competing call seen only at the pre-open check vetoes the return")
    func foreignBeforeStandbyStart() async throws {
      let rig = Rig()
      let d = rig.device
      rig.session.onStageForTesting = { stage in
        if stage == "preparing standby" { d.state.withLock { $0.activity = .foreign } }
        if stage == "standby unavailable" { d.state.withLock { $0.activity = .idle } }
        d.log.add(stage)
      }
      rig.startStandby()
      try #require(await rig.log.waitFor("standby closed"))
      try #require(await rig.log.waitFor("music"))
      #expect(rig.log.count("read foreign") == 1 && rig.log.count("native start") == 0)
      #expect(rig.log.count("write-format-1") == 1 && rig.log.count("write-format-0") == 0)
    }

    @Test("A refused background profile write cannot be retried at the next activity check")
    func refusedStandbyCooldown() async throws {
      let rig = Rig()
      rig.device.state.withLock { $0.reject = true }
      rig.startStandby()
      try #require(await rig.log.waitFor("reservation ended"))
      try #require(rig.log.count("write-format-1") == 1)
      rig.device.state.withLock { $0.reject = false }
      rig.session.updateStandby(for: rig.headset, mayStart: true)
      // A retry would already own the ticket, preventing ordinary foreground admission.
      let press = try #require(rig.session.register(RevocableStartPermission()))
      #expect(press.conflict == nil && !press.offers.isEmpty)
    }

    @Test("Fast Bluetooth shares one interval with a take and waits for its physical retirement")
    func standbyWithTake() async throws {
      let rig = Rig()
      rig.startStandby()
      try #require(await rig.log.waitFor("available"))
      #expect(rig.device.state.withLock { $0.verified } == 17)
      let claim = try await rig.enter()
      rig.device.state.withLock { $0.recording = true }
      rig.session.updateStandby(for: rig.headset, mayStart: false)
      try #require(await rig.log.waitFor("verified during take"))
      rig.device.state.withLock { $0.recording = false }
      rig.session.updateStandby(for: nil, mayStart: false)
      try #require(await rig.log.waitFor("standby closed"))
      #expect(rig.device.state.withLock { $0.verified } == nil)
      #expect(rig.release == nil)
      #expect(rig.log.count("write-format-0") == 0)
      claim.retired(42, safe: true)
      try #require(await rig.log.waitFor("return confirmed"))
      #expect(rig.log.count("native start") == 1 && rig.log.count("native stop") == 1)
      #expect(rig.log.count("write-format-1") == 1 && rig.log.count("write-format-0") == 1)
    }

    @Test("Two successive takes close their mics without dropping the prepared connection")
    func standbyAcrossRepeats() async throws {
      let rig = Rig()
      rig.startStandby()
      try #require(await rig.log.waitFor("available"))
      for turn in 1...2 {
        let claim = try await rig.enter()
        let during = "recording \(turn)"
        let after = "quiet after \(turn)"
        rig.device.state.withLock {
          $0.recording = true
          $0.validation = during
        }
        rig.session.updateStandby(for: rig.headset, mayStart: false)
        try #require(await rig.log.waitFor(during))
        rig.device.state.withLock {
          $0.recording = false
          $0.validation = after
        }
        claim.retired(42, safe: true)
        try #require(await rig.log.waitFor(after))
        #expect(rig.log.count("native stop") == 0 && rig.log.count("write-format-0") == 0)
      }
      rig.session.updateStandby(for: nil, mayStart: false)
      try #require(await rig.log.waitFor("return confirmed"))
      #expect(rig.log.count("available") == 1 && rig.log.count("native start") == 1)
      #expect(rig.log.count("native stop") == 1 && rig.log.count("write-format-0") == 1)
    }

    @Test(
      "Disable or quit drains a late Start exactly once without publishing ready",
      arguments: [false, true])
    func standbyLateStart(quit: Bool) async throws {
      let rig = Rig()
      let gate = Gate()
      defer { gate.open() }
      rig.startStandby(gate: gate)
      try #require(await rig.log.waitFor("native start"))
      if quit {
        rig.session.closeAdmission()
      } else {
        rig.session.updateStandby(for: nil, mayStart: false)
      }
      gate.open()
      if quit {
        rig.session.waitForStandbyStop(until: .now + .seconds(2))
        #expect(rig.log.count("standby release unverified") == 0)
        #expect(rig.log.count("native stop") == 1)
      }
      try #require(await rig.log.waitFor("standby closed"))
      if quit { rig.session.reopenAdmission() }
      try #require(await rig.log.waitFor("music"))
      #expect(gate.didExpire == false)
      #expect(rig.log.count("available") == 0 && rig.log.count("native stop") == 1)
      #expect(rig.log.count("write-format-0") == (quit ? 0 : 1))
    }

    @Test("Failed standby cleanup forbids an inverse and another standby on a fresh route")
    func standbyStopFailed() async throws {
      let rig = Rig()
      rig.startStandby(stopOK: false)
      try #require(await rig.log.waitFor("available"))
      rig.session.updateStandby(for: nil, mayStart: false)
      try #require(await rig.log.waitFor("standby release unverified"))
      #expect(rig.log.count("native stop") == 1 && rig.log.count("write-format-0") == 0)
      rig.device.state.withLock { $0.events = 0 }
      rig.session.updateStandby(for: rig.headset, mayStart: true)
      // No speculative command can block a normal, unenhanced recording.
      let press = try #require(rig.session.register(RevocableStartPermission()))
      #expect(press.offers.isEmpty && press.conflict == nil)
      #expect(
        await rig.session.admit(press, target: rig.target, deadline: .now + .seconds(2)) == .ready)
      #expect(rig.log.count("write-format-1") == 1)
    }

    @Test(
      "A lost standby cannot reset the headset after the client disappears",
      arguments: ["foreign", "observer and foreign", "unexpected recording"])
    func standbyLost(_ cause: String) async throws {
      let rig = Rig()
      rig.startStandby()
      try #require(await rig.log.waitFor("available"))
      let gate = Gate()
      defer { gate.open() }
      let notify = rig.device.state.withLock { state in
        switch cause {
        case "observer and foreign":
          state.invalid = true
          state.activity = .foreign
        case "foreign":
          state.activity = .foreign
          state.beforeReturn = gate
        default: state.recording = true
        }
        return state.changed
      }
      notify?()
      if cause == "foreign" {
        try #require(await rig.log.waitFor("checking"))
        rig.session.updateStandby(for: nil, mayStart: false)
        gate.open()
      }
      // Native stop leaves the fixture idle. A later quiet read cannot restore authority.
      try #require(await rig.log.waitFor("standby closed"))
      try #require(await rig.log.waitFor("music"))
      #expect(gate.didExpire == false)
      #expect(rig.log.count("native stop") == 1 && rig.log.count("unavailable") == 1)
      #expect(rig.log.count("write-format-0") == 0)
    }

    @Test(
      "A meeting or a pending speaker obligation blocks fresh standby", arguments: [true, false])
    func standbyConflict(meeting: Bool) throws {
      let rig = Rig()
      if meeting {
        rig.session.meetingChanged(true)
      } else {
        rig.session.speakerStarted("pending", permission: nil)
      }
      rig.startStandby()
      rig.session.meetingChanged(false)
      rig.session.speakerHandedOff("pending")
      // updateStandby takes its ticket synchronously, before dispatching the hardware read.
      try #require(rig.session.armCancellationTrial())
    }
  }

  /// A headset without the two-way mode. macOS opens its call mode only for a real dictation.
  extension BluetoothFormatSessionTests.Rig {
    func makeOrdinary(playing: Bool = false, musicHz: Double? = 44_100) {
      session.ordinary = [target.uid]
      device.state.withLock {
        $0.ordinary = true
        $0.playing = playing
        $0.musicHz = musicHz
      }
      startStandby()
    }

    /// The press must never wait for a check, a command or a change of mode.
    @discardableResult
    func dictate(
      _ take: String, closes: Bool = true,
      then end: @Sendable (inout BluetoothFormatSessionTests.Device.State) -> Void = { _ in }
    ) async throws -> BluetoothFormatSession.Claim {
      let permission = RevocableStartPermission()
      session.speakerStarted(take, permission: permission)
      let claim = try #require(session.register(permission))
      #expect(claim.conflict == nil)
      let result = await session.admit(claim, target: target, deadline: .now + .seconds(5))
      try #require(result == .ready)
      let held = log.count("native start") > log.count("native stop")
      device.state.withLock {
        if $0.events != 1 { $0.events = 1 }
        $0.activity = .own
        $0.recording = true
      }
      claim.allocated(42)
      session.speakerHandedOff(take)
      device.state.withLock {
        $0.recording = false
        $0.lateReads = held ? 0 : 3
        if !held { $0.activity = .idle }
        end(&$0)
      }
      if closes { claim.retired(42, safe: true) }
      return claim
    }
  }

  extension BluetoothFormatSessionTests {
    @Test("Other headsets: nothing before a dictation, then fast repeats, then one return")
    func ordinaryRepeats() async throws {
      let rig = Rig()
      var rows: [FastBluetoothTally] = []
      rig.session.onTakeStarted = {
        rows.append($1)
        return true
      }
      rig.makeOrdinary()
      try await rig.dictate("first")
      try #require(await rig.log.waitFor("available"))
      try await rig.dictate("second")
      // Our own stop sound is not music.
      let notify = rig.device.state.withLock { state in
        state.ownPlaying = true
        state.validation = "checked"
        return state.changed
      }
      notify?()
      try #require(await rig.log.waitFor("checked"))
      #expect(rig.log.count("native start") == 1 && rig.log.count("native stop") == 0)
      #expect(rig.log.count("write-") == 0 && rig.log.count("managed") == 0)
      #expect(rows.map(\.ready) == [false, true] && rows[1].start == .ready)
      rig.session.updateStandby(for: nil, mayStart: false)
      try #require(await rig.log.waitFor("return confirmed"))
      #expect(rig.log.count("write-rate-44100") == 1 && rig.log.count("write-") == 1)
    }

    @Test(
      "Other headsets: music gets its sound back, and only a new dictation can hold again",
      arguments: [true, false])
    func ordinaryMusic(before: Bool) async throws {
      let rig = Rig()
      rig.makeOrdinary(playing: before)
      try await rig.dictate("first")
      if !before {
        try #require(await rig.log.waitFor("available"))
        let notify = rig.device.state.withLock { state in
          state.playing = true
          return state.changed
        }
        notify?()
      }
      try #require(await rig.log.waitFor("return confirmed"))
      let opened = before ? 0 : 1
      #expect(rig.log.count("native start") == opened && rig.log.count("native stop") == opened)
      #expect(rig.log.count("write-rate-44100") == 1 && rig.log.count("write-") == 1)
      rig.device.state.withLock { $0.playing = false }
      rig.session.updateStandby(for: rig.headset, mayStart: true)
      #expect(rig.log.count("native start") == opened)
      let log = rig.log
      rig.session.onStandbyChanged = { log.add($0 ? "held again" : "unavailable") }
      try await rig.dictate("quiet")
      try #require(await log.waitFor("held again"))
      #expect(rig.log.count("write-") == 1)
    }

    @Test("Other headsets: a call that starts during the return cannot block the next dictation")
    func ordinaryCallDuringReturn() async throws {
      let rig = Rig()
      rig.makeOrdinary()
      rig.session.lateReturn = .milliseconds(20)
      try await rig.dictate("first")
      try #require(await rig.log.waitFor("available"))
      rig.device.state.withLock { $0.callDuringReturn = true }
      rig.session.updateStandby(for: nil, mayStart: false)
      try #require(await rig.log.waitFor("return given up"))
      let next = try #require(rig.session.register(RevocableStartPermission()))
      #expect(next.conflict == nil && rig.log.count("write-rate-44100") == 1)
    }

    @Test(
      "Other headsets: a connection that the headset closed is not held",
      arguments: ["while held", "first take", "fast repeat"])
    func ordinaryDropped(_ when: String) async throws {
      let rig = Rig()
      rig.makeOrdinary()
      if when == "fast repeat" {
        try await rig.dictate("first")
        try #require(await rig.log.waitFor("available"))
        let old = try await rig.dictate("silent", closes: false)
        rig.session.dictationEndedSilent()
        // The person presses again before the old microphone is closed.
        do {
          let next = try #require(rig.session.register(RevocableStartPermission()))
          #expect(next.conflict == rig.target.input)
          let admitted = await rig.session.admit(
            next, target: rig.target, deadline: .now + .seconds(5))
          #expect(admitted == .ready && rig.log.count("native stop") == 1)
          old.retired(42, safe: true)
        }
        try #require(await rig.log.waitFor("return confirmed"))
        #expect(rig.log.count("native start") == 1 && rig.log.count("write-rate-44100") == 1)
      } else if when == "while held" {
        try await rig.dictate("first")
        try #require(await rig.log.waitFor("available"))
        let notify = rig.device.state.withLock { state in
          state.voiceChanged = true
          return state.changed
        }
        notify?()
        try #require(await rig.log.waitFor("return confirmed"))
        #expect(rig.log.count("native stop") == 1 && rig.log.count("write-rate-44100") == 1)
        rig.device.state.withLock { $0.voiceChanged = false }
      } else {
        let claim = try await rig.dictate("first", closes: false)
        rig.session.dictationEndedSilent()
        claim.retired(42, safe: true)
        try #require(await rig.log.waitFor("claim ended"))
        #expect(rig.log.count("native start") == 0 && rig.log.count("write-") == 0)
      }
      let log = rig.log
      rig.session.onStandbyChanged = { log.add($0 ? "held again" : "unavailable") }
      try await rig.dictate("good")
      try #require(await log.waitFor("held again"))
    }

    @Test(
      "Other headsets: no hold and no command when another app has the mic, or no music rate",
      arguments: ["call", "no rate"])
    func ordinaryHandsOff(_ why: String) async throws {
      let rig = Rig()
      rig.makeOrdinary(playing: why == "no rate", musicHz: why == "no rate" ? nil : 44_100)
      try await rig.dictate("take") {
        guard why == "call" else { return }
        $0.lateReads = 0
        $0.activity = .foreign
      }
      try #require(await rig.log.waitFor(why == "call" ? "read foreign" : "return refused"))
      rig.session.updateStandby(for: nil, mayStart: false)
      #expect(rig.log.count("native start") == 0 && rig.log.count("write-") == 0)
    }

    @Test(
      "A two-way press without an early connection: the next press uses the one it opened",
      arguments: ["good sound", "call sound"])
    func twoWayRepeats(_ sound: String) async throws {
      let rig = Rig()
      let low = sound == "call sound"
      // The early connection failed, so the background waits a minute before a new try.
      rig.device.state.withLock { $0.reject = true }
      rig.startStandby()
      try #require(await rig.log.waitFor("reservation ended"))
      rig.device.state.withLock {
        $0.reject = false
        $0.entry = false
        $0.low = low
      }
      try await rig.dictate("first")
      try #require(await rig.log.waitFor(low ? "standby prepared at call sound" : "available"))
      try await rig.dictate("second")
      try await rig.dictate("third")
      #expect(rig.log.count("native start") == 1 && rig.log.count("native stop") == 0)
      #expect(rig.log.count("available") == (low ? 0 : 1))
      #expect(rig.log.count("write-format-0") == 0)
      if low {
        let notify = rig.device.state.withLock { state in
          state.playing = true
          return state.changed
        }
        notify?()
        try #require(await rig.log.waitFor("return left to macOS"))
        #expect(rig.log.count("write-format-0") == 0)
      } else {
        rig.session.updateStandby(for: nil, mayStart: false)
        try #require(await rig.log.waitFor("return confirmed"))
        #expect(rig.log.count("write-format-0") == 1)
      }
      #expect(rig.log.count("native stop") == 1)
    }

    @Test("A headset that comes back from its case gets a new connection at once")
    func backFromTheCase() async throws {
      let rig = Rig()
      rig.startStandby()
      try #require(await rig.log.waitFor("standby prepared"))
      let notify = rig.device.state.withLock { state in
        state.gone = true
        state.invalid = true
        return state.changed
      }
      notify?()
      rig.session.updateStandby(for: nil, mayStart: false)
      try #require(await rig.log.waitFor("return authority lost"))
      rig.device.state.withLock {
        $0.gone = false
        $0.events = 0
        $0.low = true
      }
      rig.startStandby()
      try #require(await rig.log.waitFor("standby prepared at call sound"))
      #expect(rig.log.count("write-format-1") == 2 && rig.log.count("write-format-0") == 0)
    }

    @Test(
      "A press records before the change is proven, and the music still comes back once",
      arguments: ["unclear", "late", "late, then off"])
    func pressBeforeProof(_ why: String) async throws {
      let rig = Rig()
      let late = why != "unclear"
      rig.device.state.withLock {
        $0.unclearEntry = !late
        $0.lateEntry = late
      }
      let permission = RevocableStartPermission()
      rig.session.speakerStarted("take", permission: permission)
      let claim = try #require(rig.session.register(permission))
      let result = await rig.session.admit(claim, target: rig.target, deadline: .now + .seconds(5))
      try #require(result == .ready)
      #expect(rig.log.count("unsettled") == 0)
      claim.allocated(42)
      rig.session.speakerHandedOff("take")
      if late {
        // The volume must stay guarded until the headset answers.
        #expect(rig.release != nil && rig.log.count("managed") == 0)
        rig.device.state.withLock {
          $0.events = 1
          $0.activity = .own
          $0.recording = true
        }
      }
      try #require(await rig.log.waitFor("observation renewed"))
      #expect(rig.release == nil && rig.log.count("managed") == 1)
      if why == "late, then off" { rig.session.enrolled = [] }
      rig.device.state.withLock {
        $0.activity = .idle
        $0.recording = false
      }
      claim.retired(42, safe: true)
      try #require(await rig.log.waitFor("return confirmed"))
      #expect(rig.log.count("write-format-1") == 1 && rig.log.count("write-format-0") == 1)
    }

    @Test(
      "Two-way quarantine times out and unwedges the next dictation",
      arguments: [true, false])
    func twoWayQuarantineTimeoutUnwedgesSession(entering: Bool) async throws {
      let rig = Rig()
      rig.session.lateReturn = .milliseconds(30)
      let gate = Gate()
      defer { gate.open() }
      let job: Task<Session.Admission, Never>?
      if entering {
        rig.device.state.withLock {
          $0.loseReadAt = 1
          $0.changeDespiteFailure = true
          $0.afterEntry = gate
        }
        let permission = RevocableStartPermission()
        rig.session.speakerStarted("test", permission: permission)
        let claim = try #require(rig.session.register(permission))
        job = Task { @MainActor in
          await rig.session.admit(claim, target: rig.target, deadline: .now + .seconds(5))
        }
        try #require(await rig.log.waitFor("write-format-1"))
      } else {
        let claim = try await rig.enter()
        rig.device.state.withLock {
          $0.loseReadAt = 2
          $0.afterReturn = gate
        }
        claim.retired(42, safe: true)
        try #require(await rig.log.waitFor("write-format-0"))
        job = nil
      }
      rig.device.state.withLock { $0.blindReads = 100 }
      gate.open()
      try #require(await rig.log.waitFor("quarantine given up"))
      if let job { #expect(await job.value == .ready) }
      #expect(rig.release == nil)
      let next = try #require(rig.session.register(RevocableStartPermission()))
      #expect(next.conflict == nil)
    }

    @Test("Invalidate clears a quarantined two-way ticket immediately")
    func invalidateDuringTwoWayQuarantineClearsImmediately() async throws {
      let rig = Rig()
      rig.session.lateReturn = .seconds(30)
      let gate = Gate()
      defer { gate.open() }
      rig.device.state.withLock {
        $0.loseReadAt = 1
        $0.changeDespiteFailure = true
        $0.afterEntry = gate
      }
      let permission = RevocableStartPermission()
      rig.session.speakerStarted("test", permission: permission)
      let claim = try #require(rig.session.register(permission))
      let job = Task { @MainActor in
        await rig.session.admit(claim, target: rig.target, deadline: .now + .seconds(5))
      }
      try #require(await rig.log.waitFor("write-format-1"))
      rig.device.state.withLock { $0.blindReads = 100 }
      gate.open()
      try #require(await rig.log.waitFor("unsettled"))
      rig.session.invalidate()
      #expect(await job.value == .cancelled)
      #expect(rig.log.count("quarantine given up") == 0)
      #expect(rig.release == nil)
      let next = try #require(rig.session.register(RevocableStartPermission()))
      #expect(next.conflict == nil)
    }

    @Test(
      "Removing enrollment or starting a meeting clears a quarantined two-way ticket",
      arguments: ["enrolled", "meeting"])
    func enrolledRemovalAndMeetingClearQuarantinedTwoWayTicket(_ cause: String) async throws {
      let rig = Rig()
      rig.session.lateReturn = .seconds(30)
      let gate = Gate()
      defer { gate.open() }
      rig.device.state.withLock {
        $0.loseReadAt = 1
        $0.changeDespiteFailure = true
        $0.afterEntry = gate
      }
      let permission = RevocableStartPermission()
      rig.session.speakerStarted("test", permission: permission)
      let claim = try #require(rig.session.register(permission))
      let job = Task { @MainActor in
        await rig.session.admit(claim, target: rig.target, deadline: .now + .seconds(5))
      }
      try #require(await rig.log.waitFor("write-format-1"))
      rig.device.state.withLock { $0.blindReads = 100 }
      gate.open()
      try #require(await rig.log.waitFor("unsettled"))
      if cause == "enrolled" {
        rig.session.enrolled = []
      } else {
        rig.session.meetingChanged(true)
      }
      #expect(await job.value == .ready)
      #expect(rig.log.count("quarantine given up") == 0)
      #expect(rig.release == nil)
      let next = try #require(rig.session.register(RevocableStartPermission()))
      #expect(next.conflict == nil)
    }

    @Test(
      "Register stops an unready standby before computing conflict and wakes when closed",
      arguments: [false, true])
    func registerStopsUnreadyStandbyBeforeEvaluatingClosingInput(ordinary: Bool) async throws {
      let rig = Rig()
      let startGate = Gate()
      defer { startGate.open() }
      if ordinary {
        rig.session.ordinary = [rig.target.uid]
        rig.device.state.withLock { $0.ordinary = true }
        rig.startStandby(gate: startGate)
        try await rig.dictate("first")
      } else {
        rig.startStandby(gate: startGate)
      }
      try #require(await rig.log.waitFor("native start"))
      let permission = RevocableStartPermission()
      rig.session.speakerStarted("next", permission: permission)
      let next = try #require(rig.session.register(permission))
      #expect(next.conflict == rig.target.input)
      let waiting = Task { @MainActor in
        await rig.session.admit(next, target: rig.target, deadline: .now + .seconds(5))
      }
      startGate.open()
      #expect(await waiting.value == .ready)
      #expect(rig.log.count("native stop") == 1)
    }

    @Test("A stalled format call expires the reservation and unwedges retries while still parked")
    func stalledCoreAudioCallExpiresReservationAndUnwedgesSession() async throws {
      let rig = Rig()
      rig.session.reservationMaxHold = .milliseconds(30)
      rig.session.workerFenceDuration = .milliseconds(150)
      let gate = Gate()
      defer { gate.open() }
      rig.device.state.withLock { $0.afterEntry = gate }
      let permission = RevocableStartPermission()
      rig.session.speakerStarted("test", permission: permission)
      let claim = try #require(rig.session.register(permission))
      let job = Task { @MainActor in
        await rig.session.admit(claim, target: rig.target, deadline: .now + .seconds(5))
      }
      try #require(await rig.log.waitFor("write-format-1"))
      // Keep the native call parked through reservation expiry and worker fence expiry.
      try #require(await rig.log.waitFor("format reservation expired"))
      #expect(await job.value == .ready)
      #expect(rig.release == nil)
      let retry = try #require(rig.session.register(RevocableStartPermission()))
      let retryResult = await rig.session.admit(
        retry, target: rig.target, deadline: .now + .seconds(5))
      #expect(retryResult == .ready)
      #expect(retry.conflict == rig.target.input)
      // Once the parked call eventually returns, stale epoch ignores it cleanly.
      gate.open()
      let after = try #require(rig.session.register(RevocableStartPermission()))
      #expect(after.conflict == nil)
    }
  }
#endif
