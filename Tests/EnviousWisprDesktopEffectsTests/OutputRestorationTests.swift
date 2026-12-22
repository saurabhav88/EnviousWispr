import CoreAudio
import Foundation
import Testing
import os

@testable import EnviousWisprAppKit
@testable import EnviousWisprDesktopEffects

// #4971 — LiveOutputVolumeEffects off-main worker queue and OutputRestoreRequest HAL transaction
// verified entirely against injected fake HAL primitives (zero speaker hardware mutations).

@Suite("Off-main output volume restoration", .tags(.productOutcome))
struct OutputRestorationTests {

  private final class FakeHardware: @unchecked Sendable {
    private let lock = NSLock()
    var deviceID: AudioDeviceID? = 7
    var currentUID: String? = "out-7"
    var layout: OutputControlLayout?
    var changeOnWrite: OutputControlLayout?
    var volumeSettable = true
    var muteSettable = true
    var volumeRead: OutputPropertyRead<Float> = .value(0.25)
    var muteRead: OutputPropertyRead<Bool> = .value(false)
    var setVolumeResult = true
    var setMuteResult = true
    var updatesHardwareOnWrite = true
    var volumeWrites: [Float] = []
    var muteWrites: [Bool] = []
    var prepareCount = 0
    var onCurrentUIDLookup: (() -> Void)?

    func findDevice(_ uid: String) -> AudioDeviceID? {
      lock.withLock { uid == "out-7" ? deviceID : nil }
    }
    func readCurrentUID(_ id: AudioDeviceID) -> String? {
      let hook = lock.withLock { onCurrentUIDLookup }
      hook?()
      return lock.withLock { deviceID == id ? currentUID : nil }
    }
    func prepareVolume(_ id: AudioDeviceID) -> Bool {
      lock.withLock {
        prepareCount += 1
        return volumeSettable
      }
    }
    func prepareMute(_ id: AudioDeviceID) -> Bool {
      lock.withLock {
        prepareCount += 1
        return muteSettable
      }
    }
    func readVolume(_ id: AudioDeviceID) -> OutputPropertyRead<Float> {
      lock.withLock { volumeRead }
    }
    func readMute(_ id: AudioDeviceID) -> OutputPropertyRead<Bool> {
      lock.withLock { muteRead }
    }
    func setVolume(_ v: Float, _ id: AudioDeviceID) -> Bool {
      lock.withLock {
        guard setVolumeResult else { return false }
        volumeWrites.append(v)
        if let changeOnWrite { layout = changeOnWrite }
        if updatesHardwareOnWrite { volumeRead = .value(v) }
        return true
      }
    }
    func setMute(_ m: Bool, _ id: AudioDeviceID) -> Bool {
      lock.withLock {
        guard setMuteResult else { return false }
        muteWrites.append(m)
        if updatesHardwareOnWrite { muteRead = .value(m) }
        return true
      }
    }
    func perform(_ req: OutputRestoreRequest) -> OutputRestoreResult {
      req.perform(
        deviceForUID: findDevice,
        currentUID: readCurrentUID,
        prepareVolume: prepareVolume,
        prepareMute: prepareMute,
        readVolume: readVolume,
        readMute: readMute,
        setVolume: setVolume,
        setMute: setMute,
        controlLayout: { _ in self.layout })
    }
  }

  private func makeRequest(
    volume: OtherAudioPropertyDisposition = .applied,
    mute: OtherAudioPropertyDisposition = .notApplied,
    appliedVolume: Float? = 0.25,
    appliedMute: Bool? = nil,
    intendedVolume: Float? = 0.25,
    intendedMute: Bool? = nil,
    originalVolume: Float? = 0.5,
    originalMute: Bool? = false,
    isOrphan: Bool = false,
    phase: OutputRestorePhase = OutputRestorePhase()
  ) -> OutputRestoreRequest {
    OutputRestoreRequest(
      original: OutputVolumeSnapshot(deviceUID: "out-7", volume: originalVolume, muted: originalMute),
      volume: volume,
      mute: mute,
      appliedVolume: appliedVolume,
      appliedMute: appliedMute,
      intendedVolume: intendedVolume,
      intendedMute: intendedMute,
      tolerance: 0.01,
      isOrphan: isOrphan,
      phase: phase)
  }

  private static func awaitSemaphore(_ semaphore: DispatchSemaphore, seconds: Double = 2) async
    -> Bool
  {
    await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        continuation.resume(returning: semaphore.wait(timeout: .now() + seconds) == .success)
      }
    }
  }

  @Test("LiveOutputVolumeEffects runs parked restore off main queue and resumes on MainActor")
  @MainActor
  func liveWorkerKeepsMainQueueResponsive() async {
    let enteredWorker = DispatchSemaphore(value: 0)
    let releaseWorker = DispatchSemaphore(value: 0)
    let mainRanBeforeRelease = OSAllocatedUnfairLock(initialState: false)
    let resultBox = OSAllocatedUnfairLock<OutputRestoreResult?>(initialState: nil)

    let effects = LiveOutputVolumeEffects { req in
      enteredWorker.signal()
      _ = releaseWorker.wait(timeout: .now() + .seconds(2))
      return OutputRestoreResult(
        volume: .restored, mute: req.mute, foundDevice: true,
        wasAbandoned: false, confirmedRestored: true)
    }

    effects.restore(makeRequest()) { result in
      #expect(Thread.isMainThread)
      resultBox.withLock { $0 = result }
    }

    #expect(await Self.awaitSemaphore(enteredWorker))

    let heartbeat = DispatchSemaphore(value: 0)
    DispatchQueue.main.async {
      mainRanBeforeRelease.withLock { $0 = true }
      heartbeat.signal()
    }
    #expect(await Self.awaitSemaphore(heartbeat, seconds: 1))
    #expect(mainRanBeforeRelease.withLock { $0 })

    releaseWorker.signal()
    // Pump main run loop so DispatchQueue.main.async completion executes.
    let deadline = ContinuousClock.now + .seconds(2)
    while resultBox.withLock({ $0 }) == nil && ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(5))
    }
    #expect(resultBox.withLock { $0?.volume } == .restored)
    #expect(resultBox.withLock { $0?.confirmedRestored } == true)
  }

  @Test("After a crash, a record without a control shape restores AirPods and spares a user's change")
  func ordinaryOrphanOnSwitchableHeadset() {
    for layout in [OutputControlLayout.shared, .channels, .unknown] {
      for (current, restored) in [(Float(0.25), true), (0.8, false)] {
        let hw = FakeHardware()
        hw.layout = layout
        hw.volumeRead = .value(current)
        let result = hw.perform(makeRequest(isOrphan: true))
        #expect(result.volume == (restored ? .restored : .skippedUserChanged))
        #expect(result.confirmedRestored)
        #expect(hw.volumeWrites == (restored ? [0.5] : []))
      }
    }
  }

  @Test("Orphan gain needs the recorded control shape before and after the write")
  func managedOrphanRecovery() throws {
    var request = makeRequest(isOrphan: true)
    let hw = FakeHardware()
    hw.layout = .shared
    let json = #"{"deviceUID":"out-7","volume":0.5,"layout":"unexpected"}"#
    request.original = try JSONDecoder().decode(OutputVolumeSnapshot.self, from: Data(json.utf8))
    #expect(hw.perform(request).volume == .applied)
    #expect(hw.volumeWrites.isEmpty)
    request.original.layout = .shared
    hw.layout = .channels
    #expect(hw.perform(request).volume == .applied)
    #expect(hw.volumeWrites.isEmpty)
    hw.layout = .shared
    hw.changeOnWrite = .channels
    let uncertain = hw.perform(request)
    #expect(uncertain.volume == .applied)
    #expect(uncertain.confirmedRestored == false)
    #expect(hw.volumeWrites == [0.5])
  }

  @Test("Post-probe user edit during final UID check skips write with skippedUserChanged")
  func postProbeUserEditDetectedBeforeWrite() {
    let hw = FakeHardware()
    hw.onCurrentUIDLookup = {
      // Simulate user dragging slider right during post-probe UID validation.
      hw.volumeRead = .value(0.8)
    }
    let result = hw.perform(makeRequest())
    #expect(result.volume == .skippedUserChanged)
    #expect(hw.volumeWrites.isEmpty)
    #expect(hw.prepareCount == 1, "capability probed once without re-probing in read")
  }

  @Test("Final UID mismatch and absent device transition cleanly to skippedDeviceGone")
  func uidGoneAndMismatchHandledCleanly() {
    let hw = FakeHardware()
    hw.deviceID = nil
    let gone = hw.perform(makeRequest())
    #expect(gone.volume == .skippedDeviceGone)
    #expect(!gone.foundDevice)

    let mismatchHw = FakeHardware()
    mismatchHw.currentUID = "other-device"
    let mismatch = mismatchHw.perform(makeRequest())
    #expect(mismatch.volume == .skippedDeviceGone)
    #expect(mismatchHw.volumeWrites.isEmpty)
  }

  @Test("Unconfirmed post-write read-back preserves recovery disposition with confirmedRestored == false even when setter returns true")
  func unconfirmedReadBackReportsFalseConfirmation() {
    let hw = FakeHardware()
    hw.updatesHardwareOnWrite = false  // Hardware still reads 0.25 after setVolume returns true
    let res = hw.perform(makeRequest())
    #expect(res.volume == .applied, "recovery record stays on disk when post-write read-back does not confirm original")
    #expect(!res.confirmedRestored)
    #expect(hw.volumeWrites == [0.5])
  }

  @Test("Setter refusal and unreadable capability both yield unresolved with confirmedRestored == false")
  func setterRefusalAndPrepareFailureYieldUnresolved() {
    let hwRefuse = FakeHardware()
    hwRefuse.setVolumeResult = false
    let refused = hwRefuse.perform(makeRequest())
    #expect(refused.volume == .unresolved)
    #expect(!refused.confirmedRestored)

    let hwUnprepared = FakeHardware()
    hwUnprepared.volumeSettable = false
    let unprepared = hwUnprepared.perform(makeRequest())
    #expect(unprepared.volume == .unresolved)
    #expect(!unprepared.confirmedRestored)
  }

  @Test("Orphan P10/P11 reference selection and abandonment phase prevent hardware write")
  func orphanReferenceAndAbandonPhase() {
    let hw = FakeHardware()
    hw.volumeRead = .value(0.25)
    let p11 = hw.perform(
      makeRequest(volume: .appliedUnconfirmed, appliedVolume: nil, intendedVolume: 0.25, isOrphan: true))
    #expect(p11.volume == .restored)
    #expect(p11.confirmedRestored)

    let hwAbandon = FakeHardware()
    let phase = OutputRestorePhase()
    hwAbandon.onCurrentUIDLookup = {
      _ = phase.abandonIfReading()
    }
    let abandoned = hwAbandon.perform(makeRequest(phase: phase))
    #expect(abandoned.wasAbandoned)
    #expect(hwAbandon.volumeWrites.isEmpty)
  }
}
