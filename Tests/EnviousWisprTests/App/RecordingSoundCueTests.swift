import AVFoundation
import EnviousWisprCore
import Foundation
import Testing
import os

@testable import EnviousWisprAppKit

/// #1342 — resource validation plus the exact-once lifecycle behavior of
/// `RecordingSoundCue`. All lifecycle tests inject a spy via
/// `RecordingSoundCue.init(playback:)`; none play real audio.
@MainActor
@Suite("Recording sound cue")
struct RecordingSoundCueTests {

  // MARK: - Catalog order

  @Test("catalog declares all twelve pairings in the founder-approved loudest-last order (#1618)")
  func pairingCatalogOrderMatchesApprovedSequence() {
    #expect(
      RecordingSoundPairing.allCases.map(\.rawValue) == [
        "dustMote", "velvetHush", "mutedConfirm", "whisperTick", "roundPebble",
        "paperTap", "softHush", "lowNod", "cloudPop", "velvetTap", "satinShift", "airGlint",
      ])
  }

  // MARK: - Asset validation

  @Test(
    "every bundled recording-sound WAV decodes, is mono/44.1kHz, short, and non-silent",
    arguments: RecordingSoundPairing.allCases, RecordingSoundMoment.allCases
  )
  func recordingSoundAssetIsUsable(
    pairing: RecordingSoundPairing,
    moment: RecordingSoundMoment
  ) throws {
    let name = "\(pairing.rawValue)_\(moment.rawValue)"
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "wav"),
      "missing bundled resource for \(name)")
    let file = try AVAudioFile(forReading: url)
    let format = file.processingFormat
    let duration = Double(file.length) / format.sampleRate

    #expect(format.channelCount == 1)
    #expect(format.sampleRate == 44_100)
    #expect((0.05...0.30).contains(duration))
    // #1413: the other-audio hold delays its apply by this constant so the start
    // cue is never cut. A start asset longer than it would be muted mid-cue.
    if moment == .start {
      #expect(duration <= RecordingSoundCue.longestStartCueSeconds)
    }

    let buffer = try #require(
      AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)))
    try file.read(into: buffer)
    let samples = try #require(buffer.floatChannelData?[0])
    let count = Int(buffer.frameLength)
    var peak: Float = 0
    var sumSquares: Float = 0
    for index in 0..<count {
      let sample = abs(samples[index])
      peak = max(peak, sample)
      sumSquares += sample * sample
    }
    let rms = sqrt(sumSquares / Float(max(count, 1)))

    #expect(rms > 0.001, "\(name) is effectively silent")
    #expect(peak > 0.02, "\(name) has no meaningful signal")
    #expect(peak < 0.98, "\(name) is clipping")
  }

  // MARK: - Lifecycle

  @Test("start fires exactly once per recording, snapshotting the pairing active at that moment")
  func cuesAreExactOnceAndSnapshotThePairing() {
    for backend in SpeechModelID.families {
      var events: [String] = []
      var cue = RecordingSoundCue { pairing, moment in
        events.append("\(pairing.rawValue):\(moment.rawValue)")
        return true
      }

      cue.handle(.idle, backend: backend, enabled: true, selectedPairing: .airGlint)
      #expect(events.isEmpty)

      cue.handle(.recording, backend: backend, enabled: true, selectedPairing: .airGlint)
      // A second `.recording` notification (repeat/duplicate) must not re-fire start.
      cue.handle(.recording, backend: backend, enabled: true, selectedPairing: .velvetTap)
      // Live setting change mid-recording must not affect the already-fired start
      // or retroactively change what the stop cue plays.
      cue.handle(.transcribing, backend: backend, enabled: false, selectedPairing: .velvetTap)
      cue.handle(.polishing, backend: backend, enabled: false, selectedPairing: .velvetTap)
      cue.handle(.complete, backend: backend, enabled: false, selectedPairing: .velvetTap)

      #expect(events == ["airGlint:start", "airGlint:stop"])
    }
  }

  @Test(
    "a direct .recording → terminal chain (cancel/capture-stall/dead-mic shape) stops exactly once")
  func directRecordingToTerminalStillStopsOnce() {
    var events: [String] = []
    var cue = RecordingSoundCue { pairing, moment in
      events.append("\(pairing.rawValue):\(moment.rawValue)")
      return true
    }

    cue.handle(.recording, backend: .parakeet, enabled: true, selectedPairing: .cloudPop)
    cue.handle(.idle, backend: .parakeet, enabled: true, selectedPairing: .cloudPop)
    // A later state in the same chain must not re-fire stop.
    cue.handle(.idle, backend: .parakeet, enabled: true, selectedPairing: .cloudPop)

    #expect(events == ["cloudPop:start", "cloudPop:stop"])
  }

  @Test("enabling the setting mid-recording does not retroactively grant an orphaned stop cue")
  func disabledSessionDoesNotGainAStopCueWhenEnabledMidRecording() {
    var events: [String] = []
    var cue = RecordingSoundCue { pairing, moment in
      events.append("\(pairing.rawValue):\(moment.rawValue)")
      return true
    }

    cue.handle(.recording, backend: .whisper, enabled: false, selectedPairing: .airGlint)
    cue.handle(.transcribing, backend: .whisper, enabled: true, selectedPairing: .velvetTap)

    #expect(events.isEmpty)
  }

  @Test(
    "cold-start .loadingModel reachable before any .recording is a safe no-op",
    arguments: SpeechModelID.families
  )
  func loadingModelBeforeRecordingDoesNotEmitAStop(backend: ASRBackendType) {
    var events: [String] = []
    var cue = RecordingSoundCue { pairing, moment in
      events.append("\(pairing.rawValue):\(moment.rawValue)")
      return true
    }

    cue.handle(.loadingModel, backend: backend, enabled: true, selectedPairing: .airGlint)
    cue.handle(.recording, backend: backend, enabled: true, selectedPairing: .airGlint)
    cue.handle(.transcribing, backend: backend, enabled: true, selectedPairing: .velvetTap)

    #expect(events.map(\.self) == ["airGlint:start", "airGlint:stop"])
  }

  @Test("a start cue that fails to play never arms an orphaned stop cue")
  func failedStartDoesNotArmAnOrphanedStop() {
    var events: [String] = []
    var cue = RecordingSoundCue { pairing, moment in
      events.append("\(pairing.rawValue):\(moment.rawValue)")
      return false  // simulates no audio output available
    }

    cue.handle(.recording, backend: .parakeet, enabled: true, selectedPairing: .airGlint)
    cue.handle(.transcribing, backend: .parakeet, enabled: true, selectedPairing: .airGlint)

    // The start attempt is observed (it was tried), but since it failed, no
    // stop cue may follow — an unmatched stop is worse than silence.
    #expect(events == ["airGlint:start"])
  }

  @Test(
    "a fast cancel immediately followed by a new recording produces two matched pairs",
    arguments: SpeechModelID.families
  )
  func rapidStartCancelStartProducesTwoMatchedPairs(backend: ASRBackendType) {
    var events: [String] = []
    var cue = RecordingSoundCue { pairing, moment in
      events.append("\(pairing.rawValue):\(moment.rawValue)")
      return true
    }

    cue.handle(.recording, backend: backend, enabled: true, selectedPairing: .airGlint)
    cue.handle(.idle, backend: backend, enabled: true, selectedPairing: .velvetTap)
    cue.handle(.loadingModel, backend: backend, enabled: true, selectedPairing: .velvetTap)
    cue.handle(.recording, backend: backend, enabled: true, selectedPairing: .velvetTap)
    cue.handle(.transcribing, backend: backend, enabled: true, selectedPairing: .cloudPop)

    #expect(
      events == ["airGlint:start", "airGlint:stop", "velvetTap:start", "velvetTap:stop"])
  }

  #if DEBUG
    private final class FakeCuePlayer: RecordingSoundPlayback, Sendable {
      let isPlaying = false
      private let ok: Bool
      private let onPlay: @Sendable () -> Void
      init(_ ok: Bool, onPlay: @escaping @Sendable () -> Void = {}) {
        self.ok = ok
        self.onPlay = onPlay
      }
      func play() -> Bool {
        onPlay()
        return ok
      }
    }

    private func makeGatedPlayer(
      _ state: OSAllocatedUnfairLock<
        (
          now: ContinuousClock.Instant, loads: Int, calls: Int, plays: Int, ok: Bool, gate: Bool,
          returned: Bool
        )
      >,
      _ entered: DispatchSemaphore, _ release: DispatchSemaphore, checkReturned: Bool = false,
      loc: SourceLocation = #_sourceLocation
    ) -> RecordingSoundCuePlayer {
      let load: @Sendable (RecordingSoundPairing, RecordingSoundMoment) -> Data? = { _, _ in
        state.withLock { $0.loads += 1 }
        return Data()
      }
      return RecordingSoundCuePlayer(now: { state.withLock { $0.now } }, loadData: load) { _ in
        let (shouldGate, ok) = state.withLock { s -> (Bool, Bool) in
          s.calls += 1
          defer { s.gate = false }
          return (s.gate, s.ok)
        }
        if shouldGate {
          entered.signal()
          #expect(release.wait(timeout: .now() + .seconds(1)) == .success, sourceLocation: loc)
          if checkReturned { #expect(state.withLock { $0.returned }, sourceLocation: loc) }
        }
        return FakeCuePlayer(ok) { state.withLock { $0.plays += 1 } }
      }
    }

    @Test("off-main cue dispatch returns immediately without blocking the caller")
    func handleDoesNotBlockMainActor() throws {
      let (entered, release) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
      let state = OSAllocatedUnfairLock(
        initialState: (
          now: ContinuousClock.now, loads: 0, calls: 0, plays: 0, ok: true, gate: true,
          returned: false
        ))
      let player = makeGatedPlayer(state, entered, release, checkReturned: true)
      var cue = RecordingSoundCue(player: player)
      cue.handle(.recording, backend: .parakeet, enabled: true, selectedPairing: .airGlint)
      state.withLock { $0.returned = true }
      try #require(entered.wait(timeout: .now() + .seconds(1)) == .success)
      #expect(player.drainForTesting(timeout: 0.02) == false)
      release.signal()
      try #require(player.drainForTesting())
    }

    @Test("failed start and stale parked cues clear #1342 markers and reuse cached WAV data")
    func failedStartAndStaleParkedCuesDropCleanly() throws {
      let (entered, release) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
      let state = OSAllocatedUnfairLock(
        initialState: (
          now: ContinuousClock.now, loads: 0, calls: 0, plays: 0, ok: false, gate: false,
          returned: false
        ))
      let player = makeGatedPlayer(state, entered, release)
      var cue = RecordingSoundCue(player: player)
      cue.handle(.recording, backend: .parakeet, enabled: true, selectedPairing: .airGlint)
      cue.handle(.transcribing, backend: .parakeet, enabled: true, selectedPairing: .airGlint)
      try #require(player.drainForTesting())
      #expect(
        state.withLock { $0.calls } == 1 && player.hasStartedBackendForTesting(.parakeet) == false)
      state.withLock { $0.ok = true }
      cue.handle(.recording, backend: .parakeet, enabled: true, selectedPairing: .airGlint)
      try #require(player.drainForTesting())
      #expect(player.hasStartedBackendForTesting(.parakeet) == true)
      state.withLock { $0.gate = true }
      player.enqueue(pairing: .airGlint, moment: .start, backend: nil)
      try #require(entered.wait(timeout: .now() + .seconds(1)) == .success)
      cue.handle(.idle, backend: .parakeet, enabled: true, selectedPairing: .airGlint)
      cue.handle(.recording, backend: .whisper, enabled: true, selectedPairing: .velvetTap)
      state.withLock { $0.now = $0.now.advanced(by: .milliseconds(600)) }
      release.signal()
      try #require(player.drainForTesting())
      #expect(
        state.withLock { $0.calls } == 3 && state.withLock { $0.plays } == 2
          && state.withLock { $0.loads } == 1)
      #expect(
        player.hasStartedBackendForTesting(.parakeet) == false
          && player.hasStartedBackendForTesting(.whisper) == false)
      cue.handle(.transcribing, backend: .whisper, enabled: true, selectedPairing: .velvetTap)
      try #require(player.drainForTesting())
      #expect(state.withLock { $0.calls } == 3 && state.withLock { $0.plays } == 2)
    }

    @Test(
      "#4773: a queued Settings preview cue is dropped when a recording starts, even with chimes off"
    )
    func queuedPreviewDropsWhenRecordingStarts() throws {
      let (entered, release) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
      let state = OSAllocatedUnfairLock(
        initialState: (
          now: ContinuousClock.now, loads: 0, calls: 0, plays: 0, ok: true, gate: true,
          returned: false
        ))
      let player = makeGatedPlayer(state, entered, release)
      var cue = RecordingSoundCue(player: player)
      player.enqueue(pairing: .airGlint, moment: .stop, backend: nil)
      try #require(entered.wait(timeout: .now() + .seconds(1)) == .success)
      cue.noteRecordingEntered()
      release.signal()
      try #require(player.drainForTesting())
      #expect(state.withLock { $0.calls } == 1 && state.withLock { $0.plays } == 0)
      player.enqueue(pairing: .airGlint, moment: .stop, backend: nil)
      try #require(player.drainForTesting())
      #expect(state.withLock { $0.plays } == 1, "control: with no recording, the preview plays")
    }

    private final class ManualTimers: Sendable {
      private let items = OSAllocatedUnfairLock(
        initialState: [(delay: Duration, action: @Sendable () -> Void)]())
      private let added = DispatchSemaphore(value: 0)
      var schedule: @Sendable (Duration, @escaping @Sendable () -> Void) -> Void {
        { [self] delay, action in
          items.withLock { $0.append((delay, action)) }
          added.signal()
        }
      }
      var delays: [Duration] { items.withLock { $0.map(\.delay) } }
      func fire(_ index: Int) { items.withLock { $0[index].action }() }
      func registered() async -> Bool {
        await Task.detached { [added] in
          (0..<2).allSatisfy { _ in added.wait(timeout: .now() + .seconds(1)) == .success }
        }.value
      }
    }

    /// A start cue stalled in setup or in `play()` until `release`; frozen clock,
    /// manual timers. `freed` turns true once the worker lets go.
    private final class StalledCueRig: Sendable {
      let timers: ManualTimers
      let entered: DispatchSemaphore
      let release: DispatchSemaphore
      let freed: OSAllocatedUnfairLock<Bool>
      let slept: OSAllocatedUnfairLock<Int>
      let plays: OSAllocatedUnfairLock<Int>
      let player: RecordingSoundCuePlayer

      init(stallInPlay: Bool) {
        let (entered, release) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        let (freed, timers) = (OSAllocatedUnfairLock(initialState: false), ManualTimers())
        let (plays, slept) = (
          OSAllocatedUnfairLock(initialState: 0), OSAllocatedUnfairLock(initialState: 0)
        )
        (self.entered, self.release, self.freed, self.timers) = (entered, release, freed, timers)
        (self.plays, self.slept) = (plays, slept)
        let stall: @Sendable () -> Void = {
          entered.signal()
          _ = release.wait(timeout: .now() + .seconds(5))  // deadline-fallback: frees the worker if the test fails
          freed.withLock { $0 = true }
        }
        let frozen = ContinuousClock.now
        player = RecordingSoundCuePlayer(
          maxCueDelay: .milliseconds(20), now: { frozen }, loadData: { _, _ in Data() },
          makePlayer: { _ in
            if !stallInPlay { stall() }
            return FakeCuePlayer(true) {
              if stallInPlay { stall() }
              plays.withLock { $0 += 1 }
            }
          },
          sleep: { _ in slept.withLock { $0 += 1 } }, schedule: timers.schedule)
      }

      @MainActor func startStalledTake() async throws -> Task<Void, Never> {
        var cue = RecordingSoundCue(player: player)
        cue.handle(.recording, backend: .parakeet, enabled: true, selectedPairing: .airGlint)
        try #require(RecordingSoundCueTests.signalled(entered))
        let settle = cue.startCueSettled(for: .parakeet)
        let waiting = Task.detached { await settle() }
        try #require(await timers.registered())
        return waiting
      }
    }

    nonisolated static func signalled(_ semaphore: DispatchSemaphore) -> Bool {
      semaphore.wait(timeout: .now() + .seconds(1)) == .success
    }

    /// False when `task` has not finished within 2 s; it is then cancelled.
    nonisolated static func joins(_ task: Task<Void, Never>) async -> Bool {
      await finishes {
        await withTaskCancellationHandler {
          await task.value
        } onCancel: {
          task.cancel()
        }
      }
    }

    /// False when `settle` has not returned within 2 s (it honours cancellation).
    nonisolated static func finishes(_ settle: @escaping @Sendable () async -> Void) async -> Bool {
      await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
        let once = OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>(initialState: done)
        let finish: @Sendable (Bool) -> Void = { result in
          once.withLock { slot -> CheckedContinuation<Bool, Never>? in
            defer { slot = nil }
            return slot
          }?.resume(returning: result)
        }
        // Unstructured on purpose: a timeout must not wait for `settle` to stop.
        let work = Task.detached {
          await settle()
          finish(true)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {  // deadline-fallback: bounds a lost settle result
          finish(false)  // before cancelling, so a cancelled wake-up cannot count as success
          work.cancel()
        }
      }
    }

    @Test("#4773: the start-cue settle wait covers a cue that played late, and skips a dropped one")
    func startCueSettleWaitsFromActualPlay() async throws {
      let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
      let ok = OSAllocatedUnfairLock(initialState: true)
      let slept = OSAllocatedUnfairLock(initialState: [Duration]())
      let plays = OSAllocatedUnfairLock(initialState: 0)
      let player = RecordingSoundCuePlayer(
        now: { clock.withLock { $0 } }, loadData: { _, _ in Data() },
        makePlayer: { _ in
          // The worker reached play() 300 ms after the cue was invoked.
          clock.withLock { $0 = $0.advanced(by: .milliseconds(300)) }
          return FakeCuePlayer(ok.withLock { $0 }) { plays.withLock { $0 += 1 } }
        },
        sleep: { duration in slept.withLock { $0.append(duration) } },
        schedule: ManualTimers().schedule)  // timers never fire: only the cue decides
      var cue = RecordingSoundCue(player: player)
      cue.handle(.recording, backend: .parakeet, enabled: true, selectedPairing: .airGlint)
      #expect(await Self.finishes(cue.startCueSettled(for: .parakeet)))
      #expect(slept.withLock { $0 } == [.seconds(RecordingSoundCue.longestStartCueSeconds)])
      cue.handle(.transcribing, backend: .parakeet, enabled: true, selectedPairing: .airGlint)
      #expect(player.drainForTesting())  // the stop cue's clock advance lands first
      ok.withLock { $0 = false }
      cue.handle(.recording, backend: .whisper, enabled: true, selectedPairing: .airGlint)
      #expect(await Self.finishes(cue.startCueSettled(for: .whisper)))
      #expect(plays.withLock { $0 } == 3, "the failing start cue never reached play()")
      #expect(slept.withLock { $0 }.count == 1, "a start cue that never played needs no wait")
    }

    @Test("#4773: the settle wait ends at the playback cutoff or the deadline, never earlier")
    func startCueSettleWaitIsBounded() async throws {
      // Still in setup at the cutoff: the wait ends there and the cue never plays.
      let setup = StalledCueRig(stallInPlay: false)
      let w1 = try await setup.startStalledTake()
      #expect(setup.timers.delays == [.milliseconds(20), .milliseconds(270)])
      setup.timers.fire(0)
      #expect(await Self.joins(w1))
      #expect(setup.freed.withLock { $0 } == false, "the wait outlived the playback cutoff")
      setup.release.signal()
      try #require(setup.player.drainForTesting())
      #expect(setup.plays.withLock { $0 } == 0, "a cue admitted after its cutoff played")
      // Admitted before the cutoff: the wait goes on and honours the cue length.
      let admitted = StalledCueRig(stallInPlay: true)
      let w2 = try await admitted.startStalledTake()
      admitted.timers.fire(0)
      admitted.release.signal()
      #expect(await Self.joins(w2))
      #expect(admitted.slept.withLock { $0 } == 1, "the cutoff released an admitted cue")
      // play() stuck past the deadline: the deadline ends the wait.
      let stuck = StalledCueRig(stallInPlay: true)
      let w3 = try await stuck.startStalledTake()
      stuck.timers.fire(1)
      #expect(await Self.joins(w3))
      #expect(stuck.freed.withLock { $0 } == false, "the wait outlived its deadline")
      stuck.release.signal()
      try #require(stuck.player.drainForTesting())
    }

    @Test("#4773: cancelling an ended take's wait frees it without marking the cue dropped")
    func cancelledSettleDoesNotResolveTheTicket() async throws {
      let rig = StalledCueRig(stallInPlay: true)
      let stale = try await rig.startStalledTake()
      stale.cancel()
      #expect(await Self.joins(stale))
      #expect(rig.freed.withLock { $0 } == false, "cancellation did not end the wait")
      let settle = RecordingSoundCue(player: rig.player).startCueSettled(for: .parakeet)
      let live = Task.detached { await settle() }
      rig.release.signal()
      #expect(await Self.joins(live))
      #expect(rig.slept.withLock { $0 } == 1, "the live wait did not see the start cue play")
    }

    private final class SlowCleanupPlayer: RecordingSoundPlayback, Sendable {
      private let onIsPlaying: @Sendable () -> Void
      init(onIsPlaying: @escaping @Sendable () -> Void) { self.onIsPlaying = onIsPlaying }
      var isPlaying: Bool {
        onIsPlaying()
        return false
      }
      func play() -> Bool { true }
    }

    @Test("#4773: the settle wait ends when the start cue plays, not after old-player cleanup")
    func startCueSettleIgnoresPlayerCleanup() async throws {
      let (release, cleanupEntered) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
      let made = OSAllocatedUnfairLock(initialState: 0)
      let slept = OSAllocatedUnfairLock(initialState: [Duration]())
      let cleanupFreed = OSAllocatedUnfairLock(initialState: false)
      let frozen = ContinuousClock.now
      let player = RecordingSoundCuePlayer(
        now: { frozen }, loadData: { _, _ in Data() },
        makePlayer: { _ in
          // The first (preview) player is slow to answer `isPlaying` at pruning.
          let n = made.withLock { count -> Int in
            count += 1
            return count
          }
          guard n == 1 else { return FakeCuePlayer(true) }
          return SlowCleanupPlayer {
            cleanupEntered.signal()
            _ = release.wait(timeout: .now() + .seconds(5))  // deadline-fallback: frees the worker if the test fails
            cleanupFreed.withLock { $0 = true }
          }
        },
        sleep: { duration in slept.withLock { $0.append(duration) } },
        schedule: ManualTimers().schedule)
      var cue = RecordingSoundCue(player: player)
      player.enqueue(pairing: .airGlint, moment: .start, backend: nil)
      try #require(player.drainForTesting())  // the slow player is now retained
      cue.handle(.recording, backend: .parakeet, enabled: true, selectedPairing: .airGlint)
      #expect(await Self.finishes(cue.startCueSettled(for: .parakeet)))
      #expect(cleanupFreed.withLock { $0 } == false, "the wait returned only after cleanup ended")
      // The wait saw the cue PLAY: a drop would return with no sleep.
      try #require(Self.signalled(cleanupEntered))
      #expect(slept.withLock { $0 } == [.seconds(RecordingSoundCue.longestStartCueSeconds)])
      release.signal()
      try #require(player.drainForTesting())
    }

    @Test("#4971: cancelled OutputRestoreCueGate drops pending start cue without arming stop cue")
    func outputGateCancelDropsCueAndUnblocksSettle() async throws {
      let played = OSAllocatedUnfairLock(initialState: [RecordingSoundMoment]())
      let player = RecordingSoundCuePlayer(
        now: { .now }, loadData: { _, _ in Data() },
        makePlayer: { _ in
          played.withLock { $0.append(.start) }
          return FakeCuePlayer(true)
        },
        sleep: { _ in },
        schedule: ManualTimers().schedule)
      var cue = RecordingSoundCue(player: player)
      let gate = OutputRestoreCueGate()

      cue.handle(
        .recording, backend: .parakeet, enabled: true, selectedPairing: .airGlint,
        outputGate: gate)
      gate.cancelAll()
      #expect(await Self.finishes(cue.startCueSettled(for: .parakeet)))
      cue.handle(.idle, backend: .parakeet, enabled: true, selectedPairing: .airGlint)
      try #require(player.drainForTesting())
      #expect(played.withLock { $0.isEmpty })
      #expect(!player.hasStartedBackendForTesting(.parakeet))
    }

    @Test(
      "#4971: gated stop cue expires cleanly past maxCueDelay and never consumes a newer take's ticket"
    )
    func outputGateExpiredOrWrongEpochStopIsDropped() async throws {
      let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
      let plays = OSAllocatedUnfairLock(initialState: 0)
      let player = RecordingSoundCuePlayer(
        now: { clock.withLock { $0 } }, loadData: { _, _ in Data() },
        makePlayer: { _ in
          plays.withLock { $0 += 1 }
          return FakeCuePlayer(true)
        },
        sleep: { _ in },
        schedule: ManualTimers().schedule)
      var cue = RecordingSoundCue(player: player)

      cue.noteRecordingEntered()
      cue.handle(.recording, backend: .parakeet, enabled: true, selectedPairing: .airGlint)
      try #require(player.drainForTesting())
      #expect(player.hasStartedBackendForTesting(.parakeet))
      #expect(plays.withLock { $0 } == 1)

      let gate = OutputRestoreCueGate()
      cue.handle(
        .transcribing, backend: .parakeet, enabled: true, selectedPairing: .airGlint,
        outputGate: gate)

      // Advance clock past maxCueDelay (500ms) BEFORE gate releases: stale stop must NOT play.
      clock.withLock { $0 = $0.advanced(by: .milliseconds(700)) }
      gate.release()
      try #require(player.drainForTesting())
      #expect(plays.withLock { $0 } == 1, "expired stop must not play")
      #expect(!player.hasStartedBackendForTesting(.parakeet))

      // Start take 2: its ticket must remain isolated from any stale ticket stop.
      cue.noteRecordingEntered()
      cue.handle(.recording, backend: .parakeet, enabled: true, selectedPairing: .airGlint)
      try #require(player.drainForTesting())
      #expect(player.hasStartedBackendForTesting(.parakeet))
      #expect(plays.withLock { $0 } == 2)

      // A mismatched stale StartCueTicket must neither play stop nor clear take 2's active marker.
      player.enqueueStop(
        pairing: .airGlint, backend: .parakeet, matchingStart: StartCueTicket(issuedAt: .now))
      try #require(player.drainForTesting())
      #expect(plays.withLock { $0 } == 2)
      #expect(player.hasStartedBackendForTesting(.parakeet))
    }

    @Test("Cue activity clears via fallback timeout when AVAudioPlayerDelegate never fires")
    func cueActivityClearsOnDelegateTimeoutFallback() async throws {
      final class SilentDelegatePlayer: RecordingSoundPlayback, Sendable {
        let outputUID: String? = "out-7"
        let isPlaying = true
        let retained = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        func onFinished(_ completion: @escaping @Sendable () -> Void) {
          retained.withLock { $0 = completion }
        }
        func play() -> Bool { true }
      }
      let playback = SilentDelegatePlayer()
      let player = RecordingSoundCuePlayer(
        cueFinishFallbackDuration: 0.05,
        now: { .now }, loadData: { _, _ in Data() }, makePlayer: { _ in playback })
      let freed = DispatchSemaphore(value: 0)
      player.enqueue(pairing: .airGlint, moment: .stop, backend: nil)
      try #require(player.drainForTesting())
      #expect(
        player.activity.reserve(
          outputUID: "out-7", whenIdle: { freed.signal() }, intercept: { $0.submit() }) == false)
      let didFree = await Task.detached { Self.signalled(freed) }.value
      #expect(didFree)
      let reReserved = player.activity.reserve(outputUID: "out-7", whenIdle: {}, intercept: { $0.submit() })
      #expect(reReserved)
      player.activity.release()
    }

    @Test(
      "An expired bound cue resolves and clears activity without waiting for reservation release")
    func expiredBoundCueClearsActivityWithoutWaitingForRelease() async throws {
      let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
      let plays = OSAllocatedUnfairLock(initialState: 0)
      let player = RecordingSoundCuePlayer(
        maxCueDelay: .milliseconds(50),
        now: { clock.withLock { $0 } }, loadData: { _, _ in Data() },
        makePlayer: { _ in FakeCuePlayer(true) { plays.withLock { $0 += 1 } } })
      var heldCue: RecordingCueActivity.Submission?
      let reserved = player.activity.reserve(
        outputUID: "headset", whenIdle: {},
        intercept: { cue in heldCue = cue })
      try #require(reserved)
      let start = player.enqueueStart(pairing: .airGlint, backend: .parakeet)
      let submission = try #require(heldCue)
      clock.withLock { $0 = $0.advanced(by: .milliseconds(200)) }
      submission.submit(boundTo: "out-7")
      try #require(player.drainForTesting())
      #expect(submission.pending == false)
      #expect(start.result == .some(nil))
      #expect(plays.withLock { $0 } == 0)
      player.activity.release()
      let freed = DispatchSemaphore(value: 0)
      if !player.activity.reserve(
        outputUID: "headset", whenIdle: { freed.signal() }, intercept: { $0.submit() })
      {
        let didFree = await Task.detached { Self.signalled(freed) }.value
        #expect(didFree)
        let reReserved = player.activity.reserve(outputUID: "headset", whenIdle: {}, intercept: { $0.submit() })
        #expect(reReserved)
      }
      player.activity.release()
    }
  #endif
}
