import CoreAudio
import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import Foundation
import Testing
import os

@testable import EnviousWisprAppKit

// #1413 — the take lifecycle of `OtherAudioHold` against fakes. Nothing here
// touches CoreAudio or Apple events; every assertion is on the fake device's
// state, the surviving record on disk, or the summary the sink received.

@MainActor
private final class FakeOutputVolume: ManagedOutputObserving {
  final class Backing: @unchecked Sendable {
    private let lock = NSLock()
    var device: OutputDeviceIdentity? = OutputDeviceIdentity(
      id: 7, uid: "out-7", transportTypeRaw: kAudioDeviceTransportTypeBuiltIn)
    var layout: OutputControlLayout?
    var volume: Float? = 0.5
    var muted: Bool? = false
    var volumeSettable = true
    var muteSettable = true
    var volumeUnreadable = false
    var muteUnreadable = false
    var refuseWrites = false
    /// After a successful write, make the read-back fail (P4).
    var unreadableAfterWrite = false
    /// Setter returns `true` without updating hardware value so immediate post-write read-back stays unconfirmed (#4971).
    var simulateUnconfirmedReadBack = false
    var nextQuantizedVolume: Float?
    var lostVolumeReads = 0
    var readsAfterWrite = 0
    var present = true
    var offMain = false
    var writes: [String] = []
    var onWrite: (@Sendable () -> Void)?
    var onReadVolume: (@Sendable () -> Void)?
    var onBeforePrepareVolume: (@Sendable () -> Void)?
    var onRestore:
      (
        (OutputRestoreRequest, @escaping @MainActor @Sendable (OutputRestoreResult) -> Void) -> Bool
      )?

    func identity(of id: AudioDeviceID) -> OutputDeviceIdentity? {
      lock.withLock { device?.id == id ? device : nil }
    }
    func device(forUID uid: String) -> AudioDeviceID? {
      lock.withLock { present && uid == device?.uid ? device?.id : nil }
    }
    func currentUID(of id: AudioDeviceID) -> String? {
      lock.withLock { present && device?.id == id ? device?.uid : nil }
    }
    func prepareVolume(_ id: AudioDeviceID) -> Bool {
      let cb = lock.withLock { onBeforePrepareVolume }
      cb?()
      return lock.withLock { volume != nil && volumeSettable }
    }
    func prepareMute(_ id: AudioDeviceID) -> Bool {
      lock.withLock { muted != nil && muteSettable }
    }
    func readVolume(of deviceID: AudioDeviceID) -> OutputPropertyRead<Float> {
      let cb = lock.withLock { onReadVolume }
      cb?()
      return lock.withLock {
        if !writes.isEmpty {
          readsAfterWrite += 1
          if readsAfterWrite <= lostVolumeReads { return .unreadable }
        }
        if volumeUnreadable { return .unreadable }
        guard let volume, volumeSettable else { return .unsupported }
        return .value(volume)
      }
    }
    func readMute(of deviceID: AudioDeviceID) -> OutputPropertyRead<Bool> {
      lock.withLock {
        if muteUnreadable { return .unreadable }
        guard let muted, muteSettable else { return .unsupported }
        return .value(muted)
      }
    }
    func setVolume(_ v: Float, of deviceID: AudioDeviceID) -> Bool {
      let (canWrite, cb): (Bool, (@Sendable () -> Void)?) = lock.withLock {
        guard volumeSettable, !refuseWrites else { return (false, nil) }
        return (true, onWrite)
      }
      guard canWrite else { return false }
      cb?()
      lock.withLock {
        writes.append("volume=\(v)")
        if !simulateUnconfirmedReadBack {
          volume = nextQuantizedVolume ?? v
          nextQuantizedVolume = nil
        }
        if unreadableAfterWrite { volumeUnreadable = true }
      }
      return true
    }
    func setMute(_ m: Bool, of deviceID: AudioDeviceID) -> Bool {
      let (canWrite, cb): (Bool, (@Sendable () -> Void)?) = lock.withLock {
        guard muteSettable, !refuseWrites else { return (false, nil) }
        return (true, onWrite)
      }
      guard canWrite else { return false }
      cb?()
      lock.withLock {
        writes.append("mute=\(m)")
        if !simulateUnconfirmedReadBack {
          muted = m
        }
        if unreadableAfterWrite { muteUnreadable = true }
      }
      return true
    }
    func performRestore(_ request: OutputRestoreRequest) -> OutputRestoreResult {
      request.perform(
        deviceForUID: { self.device(forUID: $0) },
        currentUID: { self.currentUID(of: $0) },
        prepareVolume: { self.prepareVolume($0) },
        prepareMute: { self.prepareMute($0) },
        readVolume: { self.readVolume(of: $0) },
        readMute: { self.readMute(of: $0) },
        setVolume: { self.setVolume($0, of: $1) },
        setMute: { self.setMute($0, of: $1) },
        controlLayout: { _ in self.withLock { $0.layout } })
    }
    func withLock<T>(_ body: (Backing) -> T) -> T { lock.withLock { body(self) } }
  }

  let backing = Backing()
  private let restoreQueue = DispatchQueue(label: "test.fake-output-restore", qos: .userInitiated)

  var device: OutputDeviceIdentity? {
    get { backing.withLock { $0.device } }
    set { backing.withLock { $0.device = newValue } }
  }
  var volume: Float? {
    get { backing.withLock { $0.volume } }
    set { backing.withLock { $0.volume = newValue } }
  }
  var muted: Bool? {
    get { backing.withLock { $0.muted } }
    set { backing.withLock { $0.muted = newValue } }
  }
  var volumeSettable: Bool {
    get { backing.withLock { $0.volumeSettable } }
    set { backing.withLock { $0.volumeSettable = newValue } }
  }
  var muteSettable: Bool {
    get { backing.withLock { $0.muteSettable } }
    set { backing.withLock { $0.muteSettable = newValue } }
  }
  var volumeUnreadable: Bool {
    get { backing.withLock { $0.volumeUnreadable } }
    set { backing.withLock { $0.volumeUnreadable = newValue } }
  }
  var muteUnreadable: Bool {
    get { backing.withLock { $0.muteUnreadable } }
    set { backing.withLock { $0.muteUnreadable = newValue } }
  }
  var refuseWrites: Bool {
    get { backing.withLock { $0.refuseWrites } }
    set { backing.withLock { $0.refuseWrites = newValue } }
  }
  var unreadableAfterWrite: Bool {
    get { backing.withLock { $0.unreadableAfterWrite } }
    set { backing.withLock { $0.unreadableAfterWrite = newValue } }
  }
  var simulateUnconfirmedReadBack: Bool {
    get { backing.withLock { $0.simulateUnconfirmedReadBack } }
    set { backing.withLock { $0.simulateUnconfirmedReadBack = newValue } }
  }
  var present: Bool {
    get { backing.withLock { $0.present } }
    set { backing.withLock { $0.present = newValue } }
  }
  var offMain: Bool {
    get { backing.withLock { $0.offMain } }
    set { backing.withLock { $0.offMain = newValue } }
  }
  var writes: [String] {
    get { backing.withLock { $0.writes } }
    set { backing.withLock { $0.writes = newValue } }
  }
  var onWrite: (@Sendable () -> Void)? {
    get { backing.withLock { $0.onWrite } }
    set { backing.withLock { $0.onWrite = newValue } }
  }
  var onReadVolume: (@Sendable () -> Void)? {
    get { backing.withLock { $0.onReadVolume } }
    set { backing.withLock { $0.onReadVolume = newValue } }
  }
  var onRestore:
    ((OutputRestoreRequest, @escaping @MainActor @Sendable (OutputRestoreResult) -> Void) -> Bool)?
  {
    get { backing.withLock { $0.onRestore } }
    set { backing.withLock { $0.onRestore = newValue } }
  }

  var layout: OutputControlLayout? {
    get { backing.withLock { $0.layout } }
    set { backing.withLock { $0.layout = newValue } }
  }

  func readCueOutput(_ reply: @escaping @MainActor @Sendable (String?) -> Void) {
    reply(device?.uid)
  }

  func observeSharedControls(of device: OutputDeviceIdentity) async -> OutputControlWitness? {
    guard layout == .shared else { return nil }
    return OutputControlWitness(device: device) { [backing] in
      backing.withLock { $0.layout == .shared && $0.device == device && $0.present }
    }
  }

  func identity(of id: AudioDeviceID) -> OutputDeviceIdentity? { backing.identity(of: id) }
  func device(forUID uid: String) -> AudioDeviceID? { backing.device(forUID: uid) }
  func readVolume(of device: AudioDeviceID) -> OutputPropertyRead<Float> {
    backing.readVolume(of: device)
  }
  func readWrittenVolume(of device: AudioDeviceID) -> OutputPropertyRead<Float> {
    backing.readVolume(of: device)
  }
  func readMute(of device: AudioDeviceID) -> OutputPropertyRead<Bool> {
    backing.readMute(of: device)
  }
  func setVolume(_ v: Float, of device: AudioDeviceID) -> Bool { backing.setVolume(v, of: device) }
  func setMute(_ m: Bool, of device: AudioDeviceID) -> Bool { backing.setMute(m, of: device) }

  func restore(
    _ request: OutputRestoreRequest,
    completion: @escaping @MainActor @Sendable (OutputRestoreResult) -> Void
  ) {
    if let custom = backing.withLock({ $0.onRestore }), custom(request, completion) {
      return
    }
    let offMain = backing.withLock { $0.offMain }
    let backing = backing
    if offMain {
      restoreQueue.async {
        let result = backing.performRestore(request)
        DispatchQueue.main.async { completion(result) }
      }
    } else {
      completion(backing.performRestore(request))
    }
  }
}

@MainActor
private final class FakeMedia: MediaPlaybackControlling {
  var pauseOutcome: MediaPauseOutcome = .nothingPlaying
  var resumeOutcome: MediaResumeOutcome = .nothingToResume
  var pendingPause: [(UUID, @MainActor (MediaPauseOutcome) -> Void)] = []
  var pendingResume: [(UUID, @MainActor (MediaResumeOutcome) -> Void)] = []
  var resumed: [UUID] = []
  var orphanResumes: [(UUID, [String])] = []
  var deliverPauseImmediately = true

  func pause(holdID: UUID, completion: @escaping @MainActor (MediaPauseOutcome) -> Void) {
    if deliverPauseImmediately {
      completion(pauseOutcome)
    } else {
      pendingPause.append((holdID, completion))
    }
  }
  func resume(holdID: UUID, completion: @escaping @MainActor (MediaResumeOutcome) -> Void) {
    resumed.append(holdID)
    // Serial-queue semantics: a resume queued behind a still-pending pause waits.
    if pendingPause.contains(where: { $0.0 == holdID }) {
      pendingResume.append((holdID, completion))
    } else {
      completion(resumeOutcome)
    }
  }
  /// Completes the oldest queued pause, then any resume queued behind it.
  func completeQueuedPause(with outcome: MediaPauseOutcome) {
    let (holdID, pause) = pendingPause.removeFirst()
    pause(outcome)
    if let index = pendingResume.firstIndex(where: { $0.0 == holdID }) {
      let (_, resume) = pendingResume.remove(at: index)
      resume(resumeOutcome)
    }
  }
  func resumeOrphan(
    holdID: UUID, targets: [String], completion: @escaping @MainActor (MediaResumeOutcome) -> Void
  ) {
    orphanResumes.append((holdID, targets))
    completion(resumeOutcome)
  }
  func preflightConsent(completion: @escaping @MainActor (Bool) -> Void) { completion(true) }
}

@MainActor
private final class FakeSink: OtherAudioTelemetrySink {
  var knownFacts: [OtherAudioTakeSummary] = []
  var summaries: [OtherAudioTakeSummary] = []
  var mediaSettled: [OtherAudioMediaDisposition] = []
  var crumbs: [String] = []
  var defects: [String] = []
  func recordKnownFacts(_ summary: OtherAudioTakeSummary) { knownFacts.append(summary) }
  func recordTakeSummary(_ summary: OtherAudioTakeSummary) { summaries.append(summary) }
  var mediaSettledHolds: [UUID] = []
  var mediaSettledRoutes: [String?] = []
  func recordMediaSettled(
    _ media: OtherAudioMediaDisposition, holdID: UUID, failure: String?, route: String?,
    adapterFailure: String?
  ) {
    mediaSettled.append(media)
    mediaSettledHolds.append(holdID)
    mediaSettledRoutes.append(route)
  }
  func breadcrumb(_ message: String, data: [String: String]) { crumbs.append(message) }
  func captureDefect(_ message: String, data: [String: String]) { defects.append(message) }
}

@MainActor
private struct Rig {
  let volume = FakeOutputVolume()
  let media = FakeMedia()
  let sink = FakeSink()
  let store: OtherAudioHoldStore
  let dir: URL
  let hold: OtherAudioHold
  let cues: RecordingCueActivity

  init(
    pid: Int32 = 4242, alive: @escaping @Sendable (Int32) -> Bool = { _ in false },
    cues: RecordingCueActivity = RecordingCueActivity()
  ) {
    self.cues = cues
    dir = TestTemporaryDirectory.url.appendingPathComponent(
      "other-audio-tests-\(UUID().uuidString)", isDirectory: true)
    store = OtherAudioHoldStore(directory: dir)
    let box = LogBox()
    let gate = delayGate
    hold = OtherAudioHold(
      dependencies: OtherAudioHold.Dependencies(
        effects: OtherAudioEffects(volume: volume, media: media),
        defaultOutputDeviceID: { [volume] in volume.device?.id },
        store: store, telemetry: sink,
        log: { box.lines.append($0) },
        nowMicros: {
          box.tick += 10
          return box.tick
        },
        // A no-op unless the test arms `delayGate`, in which case the sleep
        // suspends until released, and cancellation throws like the real one.
        sleep: { _ in try await gate.waitIfArmed() },
        pid: pid, isProcessAlive: alive,
        isMeetingCapturing: { [meeting] in meeting.capturing }, cues: cues))
    logBox = box
  }
  let logBox: LogBox
  /// #3972: whether an EnviousMeet meeting is starting, recording or stopping.
  let meeting = MeetingFlag()

  @MainActor
  final class MeetingFlag {
    var capturing = false
  }
  let delayGate = DelayGate()

  /// A sleep stand-in the test can hold open and release, honouring cancellation.
  /// Registration and the entry signal happen together on the main actor, so a
  /// cancellation can never land between them.
  @MainActor
  final class DelayGate {
    private var armed = false
    private var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private(set) var entered = HoldTestSignal()

    func arm() {
      precondition(waiters.isEmpty)
      armed = true
      entered = HoldTestSignal()
    }

    func waitIfArmed() async throws {
      try Task.checkCancellation()
      guard armed else { return }
      let id = UUID()
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation {
          (continuation: CheckedContinuation<Void, any Error>) in
          if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
            return
          }
          waiters[id] = continuation
          entered.signal()
        }
      } onCancel: {
        Task { @MainActor [weak self] in
          self?.waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
        }
      }
      try Task.checkCancellation()
    }

    func release() {
      armed = false
      let pending = Array(waiters.values)
      waiters.removeAll()
      pending.forEach { $0.resume() }
    }
  }

  final class LogBox {
    var lines: [String] = []
    var tick = 0
  }

  func records() -> [OtherAudioHoldRecord] { store.readAll() }

  /// Drives the recording transition and lets the apply Task run.
  func start(
    _ mode: OtherAudioWhileDictating, backend: ASRBackendType = .parakeet,
    delay: TimeInterval = 0
  ) async {
    hold.handle(.recording, backend: backend, mode: mode, startDelay: delay)
    await awaitApplyCompletion(hold.pendingApplyForTesting)
  }

  func stop(backend: ASRBackendType = .parakeet) {
    hold.handle(.transcribing, backend: backend, mode: .nothing, startDelay: 0)
  }

  func waitUntilGateIdle() async {
    await Self.waitUntilGateIdle(hold)
  }

  static func awaitSemaphore(_ semaphore: DispatchSemaphore, seconds: Double = 2) async -> Bool {
    await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        continuation.resume(returning: semaphore.wait(timeout: .now() + seconds) == .success)
      }
    }
  }

  static func waitUntilGateIdle(_ hold: OtherAudioHold, timeoutSeconds: Double = 3) async {
    let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
    while hold.isGateOpenForTesting && ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(5))
    }
  }
}

@MainActor
@Suite("Other audio hold", .tags(.productOutcome))
struct OtherAudioHoldTests {

  @Test("The stop cue remains protected through queueing, gate release and playback completion")
  func cueOwnsOutputUntilFinished() async throws {
    final class Player: RecordingSoundPlayback, Sendable {
      let outputUID: String? = "out-7"
      let isPlaying = true
      let played = DispatchSemaphore(value: 0)
      let playCount = OSAllocatedUnfairLock(initialState: 0)
      let ended = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
      func onFinished(_ completion: @escaping @Sendable () -> Void) {
        ended.withLock { $0 = completion }
      }
      func play() -> Bool {
        playCount.withLock { $0 += 1 }
        played.signal()
        return true
      }
    }
    let playback = Player()
    let now = ContinuousClock.now
    let player = RecordingSoundCuePlayer(
      now: { now }, loadData: { _, _ in Data() }, makePlayer: { _ in playback })
    let rig = Rig(cues: player.activity)
    let gate = OutputRestoreCueGate()
    let ready = HoldTestSignal()
    rig.hold.onFormatAvailabilityChanged = { ready.signal() }
    player.enqueue(pairing: .airGlint, moment: .stop, backend: nil, outputGate: gate)
    #expect(rig.hold.reserveFormatChange(outputUID: "out-7", id: UUID()) { true } == false)
    gate.release()
    try #require(await Rig.awaitSemaphore(playback.played))
    #expect(rig.hold.reserveFormatChange(outputUID: "out-7", id: UUID()) { true } == false)
    let complete = try #require(playback.ended.withLock { $0 })
    complete()
    try #require(await ready.wait())
    let id = UUID()
    try #require(rig.hold.reserveFormatChange(outputUID: "out-7", id: id) { false })
    let cancelled = OutputRestoreCueGate()
    let replaced = player.enqueueStart(
      pairing: .airGlint, backend: .parakeet, outputGate: cancelled)
    player.enqueueStop(
      pairing: .airGlint, backend: .parakeet, matchingStart: replaced, outputGate: cancelled)
    #expect(
      replaced.result != nil, "the original restore slot must cancel its replaced cue immediately")
    cancelled.cancelAll()
    let released = HoldTestSignal()
    rig.hold.onFormatAvailabilityChanged = { released.signal() }
    rig.hold.finishFormatChange(id: id)
    #expect(rig.hold.reserveFormatChange(outputUID: "out-7", id: UUID()) { true } == false)
    #expect(await released.wait())
    #expect(playback.playCount.withLock { $0 } == 1)
  }

  @Test("A cue on another output neither waits for a committed change nor blocks the next one")
  func cueFollowsActualOutput() throws {
    let rig = Rig()
    let first = UUID()
    try #require(rig.hold.reserveFormatChange(outputUID: "headset", id: first) { false })
    let cueID = rig.cues.begin()
    let submitted = OSAllocatedUnfairLock(initialState: 0)
    rig.cues.submit(
      .init(
        id: cueID,
        attempt: { _, claim in
          if claim() { submitted.withLock { $0 += 1 } }
        }, onCancel: {}))
    #expect(submitted.withLock { $0 } == 1)
    #expect(rig.store.hasSpeakerLease)
    rig.cues.playing(cueID, on: "out-7")
    rig.hold.finishFormatChange(id: first)
    #expect(submitted.withLock { $0 } == 1)
    let next = UUID()
    try #require(rig.hold.reserveFormatChange(outputUID: "headset", id: next) { false })
    rig.hold.finishFormatChange(id: next)
    #expect(rig.hold.reserveFormatChange(outputUID: "out-7", id: UUID()) { false } == false)
    rig.cues.finish(cueID)
  }

  #if DEBUG
    @Test("A cue cannot follow a changed default back onto a reserved headset")
    func cueBindsBeforePlayback() throws {
      final class Player: RecordingSoundPlayback, Sendable {
        let acceptsBinding: Bool
        let route = OSAllocatedUnfairLock(initialState: "headset")
        let played = OSAllocatedUnfairLock(initialState: [String]())
        init(_ acceptsBinding: Bool) { self.acceptsBinding = acceptsBinding }
        var outputUID: String? { route.withLock { $0 } }
        var isPlaying: Bool { false }
        func bind(to uid: String) -> Bool {
          if acceptsBinding { route.withLock { $0 = uid } }
          return true  // Only a read-back reveals whether the device actually changed.
        }
        func play() -> Bool {
          let actual = route.withLock { $0 }
          played.withLock { $0.append(actual) }
          return true
        }
      }
      // The read reports out-7. By creation time the default is the headset.
      for (binds, quit) in [(true, false), (false, false), (false, true)] {
        let playback = Player(binds)
        let now = ContinuousClock.now
        let player = RecordingSoundCuePlayer(
          now: { now }, loadData: { _, _ in Data() }, makePlayer: { _ in playback })
        let rig = Rig(cues: player.activity)
        let id = UUID()
        try #require(rig.hold.reserveFormatChange(outputUID: "headset", id: id) { false })
        player.enqueue(pairing: .airGlint, moment: .start, backend: nil)
        try #require(player.drainForTesting())
        #expect(playback.played.withLock { $0 } == (binds ? ["out-7"] : []))
        if quit { rig.hold.finishForTermination() }
        rig.hold.finishFormatChange(id: id)
        try #require(player.drainForTesting())
        #expect(playback.played.withLock { $0 } == (quit ? [] : [binds ? "out-7" : "headset"]))
      }
    }
  #endif

  @Test("A committed switch defers just its output and the surviving take reads the new level")
  func deferMatchingSpeakerChange() async throws {
    let rig = Rig()
    let id = UUID()
    rig.hold.setManagedOutput("out-7")
    try #require(rig.hold.reserveFormatChange(outputUID: "out-7", id: id) { false })
    let contender = OtherAudioHoldStore(directory: rig.dir)
    #expect(contender.tryAcquireSpeakerLease() == .heldByOtherProcess)
    rig.hold.handle(.recording, backend: .parakeet, mode: .mute, startDelay: 0, takeID: "A")
    rig.hold.handle(.idle, backend: .parakeet, mode: .nothing, startDelay: 0, takeID: "A")
    rig.hold.handle(.recording, backend: .parakeet, mode: .turnDown, startDelay: 0, takeID: "B")
    rig.hold.handle(.complete, backend: .parakeet, mode: .nothing, startDelay: 0, takeID: "A")
    rig.hold.finishFormatChange(id: UUID())
    #expect(rig.volume.writes.isEmpty)
    #expect(contender.tryAcquireSpeakerLease() == .heldByOtherProcess)
    rig.volume.volume = 0.44
    rig.volume.layout = .shared
    rig.hold.finishFormatChange(id: id)
    await awaitApplyCompletion(rig.hold.pendingApplyForTesting)
    #expect(rig.volume.volume == 0.22)
    #expect(rig.records().first?.original.layout == .shared)
    #expect(rig.hold.reserveFormatChange(outputUID: "out-7", id: UUID()) { true } == false)
    let ready = HoldTestSignal()
    rig.hold.onFormatAvailabilityChanged = { ready.signal() }
    rig.stop()
    #expect(await ready.wait())
    #expect(rig.volume.volume == 0.44)
    #expect(rig.volume.muted == false)
    #expect(contender.tryAcquireSpeakerLease() == .acquired)
  }

  @Test("A quantized reduction is restored only if the actual level stayed untouched")
  func quantizedVolume() async throws {
    let rig = Rig()
    rig.volume.layout = .shared
    rig.hold.setManagedOutput("out-7")
    rig.volume.volume = 0.44
    rig.volume.backing.withLock { $0.nextQuantizedVolume = 0.21875 }
    await rig.start(.turnDown)
    let record = try #require(rig.records().first)
    #expect(record.appliedVolume == 0.21875)
    rig.stop()
    #expect(rig.volume.volume == 0.44)
    #expect(rig.records().isEmpty)
  }

  @Test("A rounded reduction survives one missed read without guessing after two")
  func roundedVolumeReadBack() async throws {
    for (lost, edited) in [(1, false), (1, true), (2, false)] {
      let rig = Rig()
      rig.hold.setManagedOutput("out-7")
      rig.volume.layout = .shared
      rig.volume.volume = 0.44
      rig.volume.backing.withLock {
        $0.nextQuantizedVolume = 0.21875
        $0.lostVolumeReads = lost
      }
      await rig.start(.turnDown)
      let record = try #require(rig.records().first)
      #expect(rig.volume.writes == ["volume=0.22"])
      #expect(rig.volume.backing.withLock { $0.readsAfterWrite } == 2)
      #expect(record.appliedVolume == (lost == 1 ? 0.21875 : nil))
      let current: Float = edited ? 0.219 : 0.21875
      let shouldRestore = lost == 1 && !edited
      rig.volume.volume = current
      rig.stop()
      #expect(rig.volume.writes.count == (shouldRestore ? 2 : 1))
      #expect(rig.volume.volume == (shouldRestore ? 0.44 : current))
      #expect(rig.store.hasSpeakerLease == (lost == 2))
      #expect(rig.records().isEmpty == (lost == 1))

      // A process exit just after apply would leave this exact snapshot.
      let next = Rig(pid: 77)
      next.volume.layout = .shared
      next.volume.volume = current
      try next.store.write(record)
      let settled = HoldTestSignal()
      next.hold.onFormatAvailabilityChanged = { settled.signal() }
      next.hold.adoptOrphans()
      try #require(next.hold.reserveFormatChange(outputUID: "out-7", id: UUID()) { true } == false)
      try #require(await settled.wait())
      #expect(next.volume.writes.count == (shouldRestore ? 1 : 0))
      #expect(next.volume.volume == (shouldRestore ? 0.44 : current))
      #expect(next.store.hasSpeakerLease == (lost == 2))
      #expect(next.records().isEmpty == (lost == 1))
    }
  }

  @Test("A new hold takes priority over an unissued command, and a different speaker stays usable")
  func speakerPriority() async throws {
    let rig = Rig()
    let withdrawn = OSAllocatedUnfairLock(initialState: false)
    let old = UUID()
    try #require(
      rig.hold.reserveFormatChange(outputUID: "out-7", id: old) {
        withdrawn.withLock { $0 = true }
        return true
      })
    await rig.start(.mute)
    #expect(withdrawn.withLock { $0 })
    #expect(rig.volume.muted == true)
    rig.stop()
    let id = UUID()
    try #require(rig.hold.reserveFormatChange(outputUID: "other", id: id) { false })
    await rig.start(.turnDown)
    #expect(rig.volume.volume == 0.25)
    rig.stop()
    rig.hold.finishFormatChange(id: old)
    #expect(rig.store.hasSpeakerLease)
    rig.hold.finishFormatChange(id: id)
    #expect(rig.store.hasSpeakerLease == false)
  }

  @Test("A late player reply cannot block a return, release its lease, or affect another take")
  func latePlayerAndSwitch() async throws {
    let rig = Rig()
    rig.media.deliverPauseImmediately = false
    await rig.start(.pauseMusic)
    rig.stop()
    let id = UUID()
    try #require(rig.hold.reserveFormatChange(outputUID: "out-7", id: id) { false })
    rig.media.completeQueuedPause(with: .paused(targets: ["com.apple.Music"]))
    #expect(rig.store.hasSpeakerLease)
    #expect(rig.media.resumed.count == 1)
    await rig.start(.nothing)
    rig.stop()
    rig.hold.finishFormatChange(id: id)
    #expect(rig.store.hasSpeakerLease == false)
    #expect(rig.volume.writes.isEmpty)
  }

  @Test("A stalled format reservation auto-expires, releases the lease, and runs deferred work")
  func formatReservationAutoExpiresWhenSessionStalls() async throws {
    let rig = Rig()
    rig.hold.formatReservationMaxHold = .milliseconds(30)
    let id = UUID()
    try #require(rig.hold.reserveFormatChange(outputUID: "out-7", id: id) { false })
    #expect(rig.store.hasSpeakerLease)
    await rig.start(.mute)
    #expect(rig.volume.writes.isEmpty)
    let deadline = ContinuousClock.now + .seconds(2)
    while !rig.logBox.lines.contains("format_reservation_expired") && ContinuousClock.now < deadline
    {
      try? await Task.sleep(for: .milliseconds(5))
    }
    #expect(rig.logBox.lines.contains("format_reservation_expired"))
    await awaitApplyCompletion(rig.hold.pendingApplyForTesting)
    #expect(rig.volume.muted == true)
    rig.stop()
    #expect(rig.store.hasSpeakerLease == false)
  }

  @Test("Interrupting a non-revocable format change still clears the cue intercept")
  func interruptFormatChangeReleasesCueInterceptEvenWhenRevokeFails() async throws {
    let rig = Rig()
    let id = UUID()
    try #require(rig.hold.reserveFormatChange(outputUID: "out-7", id: id) { false })
    #expect(await rig.hold.meetingRecordingWillStart())
    let cueID = rig.cues.begin()
    let submitted = OSAllocatedUnfairLock(initialState: 0)
    rig.cues.submit(
      .init(
        id: cueID,
        attempt: { _, claim in
          if claim() { submitted.withLock { $0 += 1 } }
        }, onCancel: {}))
    #expect(submitted.withLock { $0 } == 1)
    #expect(rig.store.hasSpeakerLease)
    rig.cues.finish(cueID)
    rig.hold.finishFormatChange(id: id)
    #expect(rig.store.hasSpeakerLease == false)
  }

  @Test("A meeting or quit cancels a deferred edit even after hardware settles")
  func interruptDeferredHold() async throws {
    for meeting in [true, false] {
      let rig = Rig()
      let id = UUID()
      try #require(rig.hold.reserveFormatChange(outputUID: "out-7", id: id) { false })
      await rig.start(.mute)
      if meeting {
        #expect(await rig.hold.meetingRecordingWillStart())
      } else {
        rig.hold.finishForTermination()
      }
      #expect(rig.store.hasSpeakerLease)
      rig.hold.finishFormatChange(id: id)
      await awaitApplyCompletion(rig.hold.pendingApplyForTesting)
      #expect(rig.volume.writes.isEmpty)
    }
  }

  @Test("A launch recovery keeps exclusion until the original call layout returns")
  func managedLaunchRecovery() async throws {
    let rig = Rig()
    rig.volume.layout = .channels
    rig.volume.volume = 0.25
    let record = OtherAudioHoldRecord(
      id: UUID(), pid: 99, mode: "turnDown", createdAt: Date(),
      original: OutputVolumeSnapshot(deviceUID: "out-7", volume: 0.5, layout: .shared),
      intendedVolume: 0.25, volume: .applied, mute: .notApplied, appliedVolume: 0.25,
      media: .nothingPaused)
    try rig.store.write(record)
    let finished = HoldTestSignal()
    rig.hold.onFormatAvailabilityChanged = { finished.signal() }
    rig.hold.adoptOrphans()
    #expect(rig.hold.reserveFormatChange(outputUID: "out-7", id: UUID()) { true } == false)
    try #require(await finished.wait())
    #expect(rig.volume.writes.isEmpty)
    #expect(rig.store.read(id: record.id)?.volume == .applied)
    #expect(rig.store.hasSpeakerLease)
    rig.volume.layout = .shared
    rig.hold.setManagedOutput("out-7")
    await rig.start(.mute)
    rig.stop()
    #expect(rig.volume.writes == ["volume=0.5", "mute=true", "mute=false"])
    #expect(rig.records().isEmpty)
    #expect(rig.store.hasSpeakerLease == false)
  }

  @Test("A single lost read-back never leaves managed playback lowered or muted after stop")
  func missedReadBackRecoversAtStop() async throws {
    for (mode, fallback) in [
      (OtherAudioWhileDictating.turnDown, false), (.mute, false), (.mute, true),
    ] {
      let rig = Rig()
      rig.hold.setManagedOutput("out-7")
      rig.volume.layout = .shared
      if fallback { rig.volume.muted = nil }
      rig.volume.unreadableAfterWrite = true
      await rig.start(mode)
      let record = try #require(rig.records().first)
      let useMute = mode == .mute && !fallback
      try #require((useMute ? record.mute : record.volume) == .appliedUnconfirmed)
      rig.volume.unreadableAfterWrite = false
      rig.volume.volumeUnreadable = false
      rig.volume.muteUnreadable = false
      rig.stop()
      #expect(rig.volume.volume == 0.5)
      #expect(rig.volume.muted == (fallback ? nil : false))
      #expect(rig.volume.writes.count == 2)
      #expect(rig.records().isEmpty)
      #expect(rig.store.hasSpeakerLease == false)
    }
  }

  @Test("A fresh original level needs no write and an unknown change keeps the recovery obligation")
  func uncertainApplyAndUserEdit() async {
    for value: Float in [0.5, 0.38] {
      let rig = Rig()
      rig.hold.setManagedOutput("out-7")
      rig.volume.layout = .shared
      rig.volume.unreadableAfterWrite = true
      await rig.start(.turnDown)
      rig.volume.volumeUnreadable = false
      rig.volume.volume = value
      rig.stop()
      #expect(rig.volume.writes == ["volume=0.25"])
      #expect(rig.volume.volume == value)
      #expect(rig.records().isEmpty == (value == 0.5))
      #expect(rig.store.hasSpeakerLease == (value != 0.5))
    }
  }

  @Test("An unknown read-back retains the record and lease, and cannot halve the next take again")
  func managedRecovery() async throws {
    let rig = Rig()
    rig.hold.setManagedOutput("out-7")
    rig.volume.layout = .shared
    rig.volume.unreadableAfterWrite = true
    await rig.start(.turnDown)
    rig.stop()
    let record = try #require(rig.records().first)
    #expect(record.volume == .appliedUnconfirmed)
    #expect(rig.store.hasSpeakerLease)
    #expect(rig.hold.reserveFormatChange(outputUID: "out-7", id: UUID()) { true } == false)
    rig.volume.unreadableAfterWrite = false
    rig.volume.volumeUnreadable = false
    rig.volume.layout = .channels
    await rig.start(.turnDown)
    rig.stop()
    #expect(rig.volume.writes == ["volume=0.25"])
    #expect(rig.store.read(id: record.id)?.volume == .appliedUnconfirmed)
    rig.volume.layout = .shared
    await rig.start(.turnDown)
    #expect(rig.volume.writes == ["volume=0.25", "volume=0.5", "volume=0.25"])
    rig.volume.volume = 0.252
    rig.stop()
    #expect(rig.volume.volume == 0.252)
    #expect(rig.records().isEmpty)
    #expect(rig.store.hasSpeakerLease == false)
  }

  @Test("A profile change while waiting for a cue invalidates the pending volume change")
  func staleCueDelay() async throws {
    let rig = Rig()
    rig.volume.layout = .shared
    rig.hold.setManagedOutput("out-7")
    rig.delayGate.arm()
    rig.hold.handle(.recording, backend: .parakeet, mode: .turnDown, startDelay: 0.25)
    let task = try #require(rig.hold.pendingApplyForTesting)
    try #require(await rig.delayGate.entered.wait())
    rig.volume.layout = .channels
    rig.delayGate.release()
    await awaitApplyCompletion(task)
    rig.stop()
    #expect(rig.volume.writes.isEmpty)
    #expect(rig.records().isEmpty)
  }

  @Test("A mute or volume-zero hold cannot restore on the music controls at a coincident level")
  func muteDoesNotCrossProfiles() async throws {
    for fallback in [false, true] {
      let rig = Rig()
      rig.hold.setManagedOutput("out-7")
      rig.volume.layout = .shared
      if fallback { rig.volume.muted = nil }
      await rig.start(.mute)
      try #require(rig.volume.writes == [fallback ? "volume=0.0" : "mute=true"])
      rig.volume.layout = .channels
      rig.stop()
      #expect(rig.volume.writes.count == 1)
      let record = try #require(rig.records().first)
      #expect((fallback ? record.volume : record.mute) == .applied)
      #expect(rig.store.hasSpeakerLease)
    }
  }

  @Test("Turn down lowers to half after the cue delay and restores the exact original")
  func turnDownAppliesAndRestores() async {
    let rig = Rig()
    await rig.start(.turnDown)
    #expect(rig.volume.volume == 0.25)
    #expect(rig.records().first?.volume == .applied)
    rig.stop()
    #expect(rig.volume.volume == 0.5)
    #expect(rig.records().isEmpty, "record retires once every obligation is final")
    let s = rig.sink.summaries.last
    #expect(s?.volume == .restored)
    #expect(s?.mute == .notApplied)
    #expect(s?.media == .nothingPaused)
    #expect(s?.outputTransport == "built_in")
    #expect(s?.applyMicros != nil && s?.restoreMicros != nil && s?.recordMicros != nil)
  }

  @Test("Mute sets the mute flag and lifts it; the volume half is never touched")
  func muteAppliesAndRestores() async {
    let rig = Rig()
    await rig.start(.mute)
    #expect(rig.volume.muted == true)
    #expect(rig.volume.writes == ["mute=true"])
    rig.stop()
    #expect(rig.volume.muted == false)
    #expect(rig.sink.summaries.last?.mute == .restored)
    #expect(rig.sink.summaries.last?.volume == .notApplied)
  }

  @Test("Mute on a device with no mute control falls back to volume zero")
  func muteFallsBackToVolumeZero() async {
    let rig = Rig()
    rig.volume.muted = nil
    await rig.start(.mute)
    #expect(rig.volume.volume == 0)
    rig.stop()
    #expect(rig.volume.volume == 0.5)
    #expect(rig.sink.summaries.last?.volume == .restored)
  }

  @Test("An already-muted Mac is left alone under Mute: no record, no writes")
  func alreadyMutedIsNoOp() async {
    let rig = Rig()
    rig.volume.muted = true
    await rig.start(.mute)
    #expect(rig.volume.writes.isEmpty)
    #expect(rig.records().isEmpty)
    #expect(rig.sink.summaries.last?.failure == nil)
    #expect(rig.sink.summaries.last?.mute == .notApplied)
  }

  @Test("An output with neither control is reported unsupported and never written")
  func unsupportedOutput() async {
    let rig = Rig()
    rig.volume.volume = nil
    rig.volume.muted = nil
    await rig.start(.turnDown)
    #expect(rig.volume.writes.isEmpty)
    #expect(rig.records().isEmpty)
    #expect(rig.sink.summaries.last?.failure == "unsupported_output")
  }

  @Test("The record is written before the device is touched, and a failed write skips the hold")
  func recordBeforeMutation() async {
    let rig = Rig()
    // Make the directory unwritable by replacing it with a file.
    try? FileManager.default.removeItem(at: rig.dir)
    FileManager.default.createFile(atPath: rig.dir.path, contents: Data())
    await rig.start(.mute)
    #expect(rig.volume.writes.isEmpty, "no mutation without an acknowledged record")
    #expect(rig.sink.summaries.last?.failure == "record_failed")
    #expect(rig.sink.defects.isEmpty, "a storage condition is not an app defect")
  }

  @Test("Nothing mode writes nothing, reports nothing")
  func nothingIsSilent() async {
    let rig = Rig()
    await rig.start(.nothing)
    rig.stop()
    #expect(rig.volume.writes.isEmpty)
    #expect(rig.sink.summaries.isEmpty)
    #expect(rig.records().isEmpty)
  }

  @Test(
    "A user volume change during the take wins: skipped_user_changed, original not written back")
  func userChangeWins() async {
    let rig = Rig()
    await rig.start(.turnDown)
    rig.volume.volume = 0.8  // the user pressed volume up
    rig.stop()
    #expect(rig.volume.volume == 0.8)
    #expect(rig.sink.summaries.last?.volume == .skippedUserChanged)
    #expect(rig.records().isEmpty)
  }

  @Test("Volume moved while our mute is still on: mute is lifted, the new volume is kept")
  func perPropertyRestore() async {
    let rig = Rig()
    await rig.start(.mute)
    rig.volume.volume = 0.9  // user changed volume via another app while muted
    rig.stop()
    #expect(rig.volume.muted == false)
    #expect(rig.volume.volume == 0.9)
    #expect(rig.sink.summaries.last?.mute == .restored)
  }

  @Test("The tolerance is 0.01: just inside restores, just outside is a user change")
  func toleranceBoundary() async {
    let inside = Rig()
    await inside.start(.turnDown)
    inside.volume.volume = 0.25 + 0.009
    inside.stop()
    #expect(inside.sink.summaries.last?.volume == .restored)

    let outside = Rig()
    await outside.start(.turnDown)
    outside.volume.volume = 0.25 + 0.02
    outside.stop()
    #expect(outside.sink.summaries.last?.volume == .skippedUserChanged)
  }

  @Test("A take that ends before the delayed apply cancels it: nothing written, record retires")
  func endInsideDelayCancels() async throws {
    let rig = Rig()
    rig.hold.handle(.recording, backend: .parakeet, mode: .mute, startDelay: 0.25)
    let task = try #require(rig.hold.pendingApplyForTesting)
    rig.stop()
    await awaitApplyCompletion(task)
    #expect(rig.volume.writes.isEmpty)
    #expect(rig.records().isEmpty)
    #expect(rig.sink.summaries.last?.mute == .notApplied)
  }

  @Test("#4773: the apply waits for the start cue to settle before lowering the output")
  func applyWaitsForStartCueSettled() async throws {
    let rig = Rig()
    rig.delayGate.arm()
    let gate = rig.delayGate
    rig.hold.handle(
      .recording, backend: .parakeet, mode: .mute, startDelay: 0,
      startCueSettled: { try? await gate.waitIfArmed() })
    let task = try #require(rig.hold.pendingApplyForTesting)
    #expect(await rig.delayGate.entered.wait())
    #expect(rig.volume.writes.isEmpty, "muted before the start cue settled")
    rig.delayGate.release()
    await awaitApplyCompletion(task)
    #expect(rig.volume.writes == ["mute=true"])
    rig.stop()
  }

  @Test("A change during the cue delay leaves that property alone")
  func changeDuringDelay() async throws {
    let rig = Rig()
    rig.delayGate.arm()
    rig.hold.handle(.recording, backend: .parakeet, mode: .turnDown, startDelay: 0.25)
    let task = try #require(rig.hold.pendingApplyForTesting)
    #expect(await rig.delayGate.entered.wait())
    rig.volume.volume = 0.7  // user moved it before we applied
    rig.delayGate.release()
    await awaitApplyCompletion(task)
    #expect(rig.volume.writes.isEmpty)
    rig.stop()
    #expect(rig.volume.volume == 0.7)
    #expect(rig.sink.summaries.last?.volume == .notApplied)
  }

  @Test("A transition from the other backend never restores the running hold")
  func otherBackendIgnored() async {
    let rig = Rig()
    await rig.start(.mute, backend: .parakeet)
    rig.stop(backend: .whisper)
    #expect(rig.volume.muted == true, "still held")
    rig.stop(backend: .parakeet)
    #expect(rig.volume.muted == false)
  }

  @Test("Device gone at restore: skipped_device_gone, no write to any other device")
  func deviceGone() async {
    let rig = Rig()
    await rig.start(.mute)
    rig.volume.present = false
    rig.stop()
    #expect(rig.volume.writes == ["mute=true"])
    #expect(rig.sink.summaries.last?.mute == .skippedDeviceGone)
    #expect(rig.records().isEmpty)
  }

  @Test("A restore read failure is unresolved: never reported restored, record still retires")
  func restoreReadFailure() async {
    let rig = Rig()
    await rig.start(.turnDown)
    rig.volume.volumeUnreadable = true
    rig.stop()
    #expect(rig.sink.summaries.last?.volume == .unresolved)
    #expect(rig.volume.writes == ["volume=0.25"], "no blind write")
    #expect(rig.records().isEmpty, "unresolved is a final disposition (R2)")
  }

  @Test("Pause music: resumes only what it paused, and the record waits for the media half")
  func pauseMusicResumesOwnPause() async {
    let rig = Rig()
    rig.media.pauseOutcome = .paused(targets: ["com.spotify.client"])
    rig.media.resumeOutcome = .resumed
    await rig.start(.pauseMusic)
    #expect(rig.records().first?.pausedTargets == ["com.spotify.client"])
    #expect(rig.records().first?.media == .pending)
    rig.stop()
    #expect(rig.media.resumed.count == 1)
    #expect(rig.sink.mediaSettled.last == .resumed)
    #expect(rig.records().isEmpty)
    #expect(rig.volume.writes.isEmpty, "pause music never touches the device")
  }

  @Test(
    "v1.1: the route and adapter failure ride the summary; source changed settles as its own value")
  func pauseMusicRouteFacts() async {
    let rig = Rig()
    rig.media.pauseOutcome = MediaPauseOutcome(
      .paused(targets: ["adapter:com.google.Chrome|yt-1"]), route: .adapter)
    rig.media.resumeOutcome = .sourceChanged
    await rig.start(.pauseMusic)
    #expect(rig.records().first?.pausedTargets == ["adapter:com.google.Chrome|yt-1"])
    rig.stop()
    #expect(rig.sink.summaries.last?.mediaRoute == "adapter")
    #expect(rig.sink.summaries.last?.adapterFailure == nil)
    #expect(rig.sink.mediaSettled.last == .sourceChanged)
    #expect(rig.sink.mediaSettledRoutes.last == "adapter")
    #expect(rig.sink.summaries.last?.failure == nil, "source changed is not our failure")
    #expect(rig.records().isEmpty, "source_changed is final: the record retires")

    let fallback = Rig()
    fallback.media.pauseOutcome = MediaPauseOutcome(
      .nothingPlaying, route: .none, adapterFailure: "load")
    await fallback.start(.pauseMusic)
    fallback.stop()
    #expect(fallback.sink.summaries.last?.mediaRoute == "none")
    #expect(fallback.sink.summaries.last?.adapterFailure == "load")
    #expect(fallback.sink.crumbs.contains("other_audio media route"))
  }

  @Test("Pause music runs with no output device at all; the volume modes do not")
  func pauseMusicNeedsNoOutputDevice() async {
    let rig = Rig()
    rig.volume.device = nil
    rig.media.pauseOutcome = MediaPauseOutcome(
      .paused(targets: ["adapter:com.google.Chrome\u{1F}yt\u{1F}"]), route: .adapter)
    rig.media.resumeOutcome = .resumed
    await rig.start(.pauseMusic)
    #expect(rig.records().first?.media == .pending, "the take opened without a device")
    #expect(rig.media.resumed.isEmpty, "not yet ended")
    rig.stop()
    #expect(rig.sink.summaries.last?.media == .resumed || rig.sink.mediaSettled.last == .resumed)
    #expect(rig.sink.summaries.last?.outputTransport == "none")
    #expect(rig.sink.summaries.last?.failure == nil)
    #expect(rig.records().isEmpty)

    let muteRig = Rig()
    muteRig.volume.device = nil
    await muteRig.start(.mute)
    #expect(muteRig.sink.summaries.last?.failure == "no_output_device")
    #expect(muteRig.records().isEmpty)
  }

  @Test("Pause music with nothing playing settles at once and needs no resume")
  func pauseMusicNothingPlaying() async {
    let rig = Rig()
    rig.media.pauseOutcome = .nothingPlaying
    await rig.start(.pauseMusic)
    rig.stop()
    #expect(rig.media.resumed.isEmpty)
    #expect(rig.sink.summaries.last?.media == .nothingPaused)
    #expect(rig.records().isEmpty)
  }

  @Test("A pause completing after the take ended still creates a resume, keyed to its own hold")
  func latePauseCompletion() async {
    let rig = Rig()
    rig.media.deliverPauseImmediately = false
    rig.media.resumeOutcome = .resumed
    await rig.start(.pauseMusic)
    rig.stop()
    #expect(rig.media.resumed.count == 1, "resume is enqueued behind the pause regardless")
    #expect(rig.sink.summaries.last?.media == .pending)
    let holdID = rig.media.pendingPause.first!.0
    // The queued pause now completes for the OLD hold, then its queued resume runs.
    rig.media.completeQueuedPause(with: .paused(targets: ["com.apple.Music"]))
    #expect(rig.sink.mediaSettled.last == .resumed)
    #expect(rig.store.read(id: holdID) == nil, "retired only after the media half settled")
  }

  @Test("Orphan with a confirmed applied value is restored at launch and retired")
  func orphanAppliedRestored() async {
    var deadDir: URL!
    do {
      let dead = Rig(pid: 9999)
      deadDir = dead.dir
      await dead.start(.turnDown)
      // Process "dies": the record stays, the device stays lowered.
      let record = dead.records().first!
      #expect(record.volume == .applied)
    }

    let next = Rig(pid: 1)
    next.volume.volume = 0.25  // still at our applied level
    let store = OtherAudioHoldStore(directory: deadDir)
    let hold = OtherAudioHold(
      dependencies: OtherAudioHold.Dependencies(
        effects: OtherAudioEffects(volume: next.volume, media: next.media),
        defaultOutputDeviceID: { 7 },
        store: store, telemetry: next.sink, log: { _ in }, nowMicros: { 0 },
        sleep: { _ in }, pid: 1, isProcessAlive: { _ in false }))
    hold.adoptOrphans()
    await Rig.waitUntilGateIdle(hold)
    #expect(next.volume.volume == 0.5)
    #expect(store.readAll().isEmpty)
  }

  @Test("Orphan without a read-back compares against the intended value; a live pid is left alone")
  func orphanUnconfirmedAndLivePid() async {
    let dir = TestTemporaryDirectory.url.appendingPathComponent(UUID().uuidString)
    let store = OtherAudioHoldStore(directory: dir)
    var unconfirmed = OtherAudioHoldRecord(
      id: UUID(), pid: 77, mode: "mute", createdAt: Date(),
      original: OutputVolumeSnapshot(deviceUID: "out-7", volume: 0.5, muted: false),
      intendedMute: true, volume: .notApplied, mute: .appliedUnconfirmed, media: .nothingPaused)
    try! store.write(unconfirmed)
    unconfirmed.id = UUID()
    unconfirmed.pid = 78
    try! store.write(unconfirmed)

    let rig = Rig(pid: 1, alive: { $0 == 78 })
    rig.volume.muted = true  // matches the intended value
    let hold = OtherAudioHold(
      dependencies: OtherAudioHold.Dependencies(
        effects: OtherAudioEffects(volume: rig.volume, media: rig.media),
        defaultOutputDeviceID: { 7 },
        store: store, telemetry: rig.sink, log: { _ in }, nowMicros: { 0 },
        sleep: { _ in }, pid: 1, isProcessAlive: { $0 == 78 }))
    hold.adoptOrphans()
    await Rig.waitUntilGateIdle(hold)
    #expect(rig.volume.muted == false, "P11: intended matched, original written back")
    #expect(store.readAll().count == 1, "the live-pid record is untouched")
    #expect(store.readAll().first?.pid == 78)
  }

  @Test("An undecodable record file is deleted at launch without any device command (R6)")
  func rejectedFile() async {
    let rig = Rig()
    try! "not json".write(
      to: rig.dir.appendingPathComponent("\(UUID().uuidString).json"), atomically: true,
      encoding: .utf8)
    rig.hold.adoptOrphans()
    await rig.waitUntilGateIdle()
    #expect(rig.volume.writes.isEmpty)
    let remainingNonDot = try! FileManager.default.contentsOfDirectory(atPath: rig.dir.path)
      .filter { !$0.hasPrefix(".") }
    #expect(remainingNonDot.isEmpty)
    #expect(rig.sink.crumbs.contains("other_audio record_rejected"))
  }

  @Test(
    "willTerminate performs zero HAL calls and preserves applied record on disk while clearing unapplied state"
  )
  func terminationFinishesLive() async {
    let rig = Rig()
    await rig.start(.mute)
    #expect(rig.volume.writes == ["mute=true"])
    rig.hold.finishForTermination()
    #expect(rig.volume.writes == ["mute=true"], "willTerminate must issue zero HAL restore calls")
    #expect(rig.volume.muted == true)
    #expect(rig.records().count == 1, "applied record survives on disk for next launch adoption")

    let unapplied = Rig()
    unapplied.delayGate.arm()
    unapplied.hold.handle(.recording, backend: .parakeet, mode: .turnDown, startDelay: 0.25)
    #expect(await unapplied.delayGate.entered.wait())
    unapplied.hold.finishForTermination()
    #expect(unapplied.volume.writes.isEmpty)
    #expect(
      unapplied.records().isEmpty,
      "unapplied .appliedUnconfirmed reverts to .notApplied and retires")
  }

  @Test("Two records never touch each other: retiring A leaves B on disk")
  func recordIsolation() async {
    let a = Rig()
    await a.start(.mute)
    let b = OtherAudioHoldRecord(
      id: UUID(), pid: 5, mode: "mute", createdAt: Date(),
      original: OutputVolumeSnapshot(deviceUID: "x", volume: nil, muted: false),
      intendedMute: true, volume: .notApplied, mute: .applied, appliedMute: true,
      media: .nothingPaused)
    try! a.store.write(b)
    a.stop()
    #expect(a.records().map(\.id) == [b.id])
  }

  @Test("Mute on an output with neither control is reported unsupported, and the note names Mute")
  func muteUnsupportedBoth() async {
    let rig = Rig()
    rig.volume.volume = nil
    rig.volume.muted = nil
    await rig.start(.mute)
    #expect(rig.volume.writes.isEmpty && rig.records().isEmpty)
    #expect(rig.sink.summaries.last?.failure == "unsupported_output")
    #expect(rig.hold.isModeAvailable(.mute) == false)
    #expect(rig.hold.isModeAvailable(.turnDown) == false)
    #expect(rig.hold.isModeAvailable(.pauseMusic) == true)
  }

  @Test(
    "A property that cannot be READ is not 'unsupported': the take is skipped, the mode stays available"
  )
  func unreadableIsNotUnsupported() async {
    let rig = Rig()
    rig.volume.muteUnreadable = true
    await rig.start(.mute)
    #expect(rig.volume.writes.isEmpty, "no volume-zero fallback on a read failure")
    #expect(rig.records().isEmpty)
    #expect(rig.sink.summaries.last?.failure == "output_read_failed")
    #expect(rig.hold.isModeAvailable(.mute) == true)
  }

  @Test("A refused device write is not_applied and never restored")
  func refusedWrite() async {
    let rig = Rig()
    rig.volume.refuseWrites = true
    await rig.start(.turnDown)
    #expect(rig.volume.writes.isEmpty)
    #expect(rig.records().first?.volume == .notApplied)
    rig.stop()
    #expect(rig.sink.summaries.last?.volume == .notApplied)
    #expect(rig.records().isEmpty)
  }

  @Test(
    "A write whose read-back fails stays applied_unconfirmed, then unresolved at the end (P4, P5)")
  func writeWithoutReadBack() async {
    let rig = Rig()
    rig.volume.unreadableAfterWrite = true
    await rig.start(.turnDown)
    #expect(rig.records().first?.volume == .appliedUnconfirmed)
    rig.stop()
    #expect(rig.sink.summaries.last?.volume == .unresolved)
    #expect(rig.sink.summaries.last?.failure == "restore_failed")
    #expect(rig.volume.writes == ["volume=0.25"], "no blind restore write")
    #expect(rig.records().isEmpty, "unresolved is final (R2)")
    #expect(rig.sink.defects.isEmpty, "a read failure is a condition, not our defect")
  }

  @Test("A restore write that is refused is unresolved and reported as restore_failed")
  func restoreWriteRefused() async {
    let rig = Rig()
    await rig.start(.mute)
    rig.volume.refuseWrites = true
    rig.stop()
    #expect(rig.volume.muted == true)
    #expect(rig.sink.summaries.last?.mute == .unresolved)
    #expect(rig.sink.summaries.last?.failure == "restore_failed")
  }

  @Test("A failed record update preserves the recovery copy even when deletion is possible (R4)")
  func recordUpdateFailureKeepsRecord() async throws {
    let rig = Rig()
    await rig.start(.mute)
    let record = try #require(rig.records().first)
    // Block ONLY the temporary-file write by squatting its path with a directory.
    // The parent stays writable, so the old unconditional deletion would still
    // have removed the final record: this row tells the fixed code from it.
    let blockedTemporaryFile = rig.dir.appendingPathComponent(
      ".\(record.id.uuidString).json.tmp", isDirectory: true)
    try FileManager.default.createDirectory(
      at: blockedTemporaryFile, withIntermediateDirectories: false)
    let probe = rig.dir.appendingPathComponent("deletion-probe")
    try Data([1]).write(to: probe)
    try FileManager.default.removeItem(at: probe)

    rig.stop()
    #expect(rig.volume.muted == false, "the live restore still happens")
    #expect(rig.records().count == 1, "the stale recovery copy survives")
    #expect(
      rig.store.read(id: record.id)?.mute == .applied, "disk still says applied; nothing lied")
    #expect(rig.sink.crumbs.contains("other_audio record_stale"))
  }

  @Test("The record is on disk BEFORE the device is written (P1)")
  func recordPrecedesMutation() async {
    let rig = Rig()
    let recordsAtWrite = OSAllocatedUnfairLock(initialState: -1)
    let store = rig.store
    rig.volume.onWrite = {
      recordsAtWrite.withLock { $0 = store.readAll().count }
    }
    await rig.start(.mute)
    #expect(recordsAtWrite.withLock { $0 } == 1)
  }

  @Test("An orphan whose properties are already final is left untouched (P12)")
  func orphanFinalLeftAlone() async {
    let dir = TestTemporaryDirectory.url.appendingPathComponent(UUID().uuidString)
    let store = OtherAudioHoldStore(directory: dir)
    var record = OtherAudioHoldRecord(
      id: UUID(), pid: 77, mode: "mute", createdAt: Date(),
      original: OutputVolumeSnapshot(deviceUID: "out-7", volume: 0.5, muted: false),
      intendedMute: true, volume: .notApplied, mute: .skippedUserChanged, media: .nothingPaused)
    try! store.write(record)
    record.id = UUID()
    record.mute = .restored
    try! store.write(record)
    let rig = Rig(pid: 1)
    rig.volume.muted = true
    let hold = OtherAudioHold(
      dependencies: OtherAudioHold.Dependencies(
        effects: OtherAudioEffects(volume: rig.volume, media: rig.media),
        defaultOutputDeviceID: { 7 },
        store: store, telemetry: rig.sink, log: { _ in }, nowMicros: { 0 },
        sleep: { _ in }, pid: 1, isProcessAlive: { _ in false }))
    hold.adoptOrphans()
    await Rig.waitUntilGateIdle(hold)
    #expect(rig.volume.writes.isEmpty)
    #expect(store.readAll().isEmpty, "final records retire without any device command")
  }

  @Test("A late media settlement for take A never touches take B's record or row")
  func lateMediaAfterNewHold() async {
    let rig = Rig()
    rig.media.deliverPauseImmediately = false
    rig.media.resumeOutcome = .resumed
    await rig.start(.pauseMusic)
    rig.stop()
    let holdA = rig.media.pendingPause.first!.0
    // Take B starts and ends under Mute while A's pause is still queued.
    rig.media.deliverPauseImmediately = true
    await rig.start(.mute)
    let holdB = rig.records().first { $0.mode == "mute" }!.id
    rig.media.completeQueuedPause(with: .paused(targets: ["com.apple.Music"]))
    #expect(rig.sink.mediaSettledHolds.last == holdA)
    #expect(rig.store.read(id: holdB)?.pausedTargets == [], "B untouched")
    #expect(rig.store.read(id: holdA) == nil, "A retired after its media settled")
    rig.stop()
    #expect(rig.records().isEmpty)
  }

  @Test("Repeated transitions apply and restore exactly once per take, for either backend")
  func exactOnceBothBackends() async {
    let rig = Rig()
    for backend in [ASRBackendType.parakeet, .whisper] {
      await rig.start(.mute, backend: backend)
      rig.hold.handle(.recording, backend: backend, mode: .mute, startDelay: 0)  // repeated
      await awaitApplyCompletion(rig.hold.pendingApplyForTesting)
      #expect(rig.volume.writes.filter { $0 == "mute=true" }.count == 1)
      rig.hold.handle(.transcribing, backend: backend, mode: .mute, startDelay: 0)
      rig.hold.handle(.polishing, backend: backend, mode: .mute, startDelay: 0)
      rig.hold.handle(.complete, backend: backend, mode: .mute, startDelay: 0)
      #expect(rig.volume.writes.filter { $0 == "mute=false" }.count == 1)
      #expect(rig.sink.summaries.count == 1)
      rig.volume.writes.removeAll()
      rig.sink.summaries.removeAll()
    }
  }

  @Test("A take that ends while the delayed apply is asleep cancels it (nothing written)")
  func endWhileAsleepCancels() async throws {
    let rig = Rig()
    rig.delayGate.arm()
    rig.hold.handle(.recording, backend: .parakeet, mode: .mute, startDelay: 0.25)
    let task = try #require(rig.hold.pendingApplyForTesting)
    #expect(await rig.delayGate.entered.wait())
    rig.stop()
    // The gate is NOT released: cancellation itself must unblock the sleep.
    await awaitApplyCompletion(task)
    #expect(rig.volume.writes.isEmpty)
    #expect(rig.records().isEmpty)
    #expect(rig.sink.summaries.last?.mute == .notApplied)
  }

  @Test(
    "take-end restore does not block the main queue while an output property read is parked (#4971 repro)"
  )
  func stopDoesNotBlockMainQueueWhileOutputReadBlocks() async {
    let rig = Rig()
    rig.volume.offMain = true
    await rig.start(.turnDown)
    #expect(rig.volume.volume == 0.25)

    let lock = NSLock()
    var mainRanWhileParked = false
    let enteredRead = DispatchSemaphore(value: 0)
    let releaseRead = DispatchSemaphore(value: 0)
    let volumeBacking = rig.volume.backing
    rig.volume.onReadVolume = {
      volumeBacking.withLock { $0.onReadVolume = nil }
      enteredRead.signal()
      _ = releaseRead.wait(timeout: .now() + .seconds(2))
    }

    rig.stop()
    #expect(await Rig.awaitSemaphore(enteredRead))

    let heartbeatRan = DispatchSemaphore(value: 0)
    DispatchQueue.main.async {
      lock.withLock { mainRanWhileParked = true }
      heartbeatRan.signal()
    }
    #expect(await Rig.awaitSemaphore(heartbeatRan, seconds: 1))
    let ranDuringRestore = lock.withLock { mainRanWhileParked }
    #expect(ranDuringRestore, "main queue must remain responsive while output read is parked")

    releaseRead.signal()
    await rig.waitUntilGateIdle()
    #expect(rig.volume.volume == 0.5)
  }

  @Test(
    "launch orphan adoption does not block the main queue while an output property read is parked (#4971 repro)"
  )
  func adoptOrphansDoesNotBlockMainQueueWhileOutputReadBlocks() async {
    let dir = TestTemporaryDirectory.url.appendingPathComponent(
      "other-audio-launch-repro-\(UUID().uuidString)", isDirectory: true)
    let orphanID = UUID()
    do {
      let deadStore = OtherAudioHoldStore(directory: dir)
      let orphan = OtherAudioHoldRecord(
        id: orphanID, pid: 9999, mode: "turnDown", createdAt: Date(),
        original: OutputVolumeSnapshot(deviceUID: "out-7", volume: 0.5, muted: false),
        intendedVolume: 0.25, volume: .applied, mute: .notApplied, appliedVolume: 0.25,
        media: .nothingPaused)
      try! deadStore.write(orphan)
    }

    let nextVolume = FakeOutputVolume()
    nextVolume.offMain = true
    nextVolume.volume = 0.25
    let nextSink = FakeSink()
    let nextStore = OtherAudioHoldStore(directory: dir)
    let lock = NSLock()
    var mainRanWhileParked = false
    let enteredRead = DispatchSemaphore(value: 0)
    let releaseRead = DispatchSemaphore(value: 0)
    let nextBacking = nextVolume.backing
    nextVolume.onReadVolume = {
      nextBacking.withLock { $0.onReadVolume = nil }
      enteredRead.signal()
      _ = releaseRead.wait(timeout: .now() + .seconds(2))
    }

    let hold = OtherAudioHold(
      dependencies: OtherAudioHold.Dependencies(
        effects: OtherAudioEffects(volume: nextVolume, media: FakeMedia()),
        defaultOutputDeviceID: { 7 },
        store: nextStore, telemetry: nextSink, log: { _ in }, nowMicros: { 0 },
        sleep: { _ in }, pid: 1, isProcessAlive: { _ in false }))

    hold.adoptOrphans()
    #expect(await Rig.awaitSemaphore(enteredRead))

    let heartbeatRan = DispatchSemaphore(value: 0)
    DispatchQueue.main.async {
      lock.withLock { mainRanWhileParked = true }
      heartbeatRan.signal()
    }
    #expect(await Rig.awaitSemaphore(heartbeatRan, seconds: 1))
    let ranDuringAdopt = lock.withLock { mainRanWhileParked }
    #expect(
      ranDuringAdopt, "main queue must remain responsive while adoptOrphans output read is parked")

    releaseRead.signal()
    await Rig.waitUntilGateIdle(hold)
    #expect(nextVolume.volume == 0.5)
    #expect(nextStore.read(id: orphanID) == nil)
  }

  @Test(
    "Cross-process .speaker.lock blocks concurrent volume edits and stays held if read-back is unconfirmed"
  )
  func crossProcessSpeakerLeaseAndConfirmationGating() async {
    let dir = TestTemporaryDirectory.url.appendingPathComponent(
      "other-audio-lease-\(UUID().uuidString)", isDirectory: true)
    let storeA = OtherAudioHoldStore(directory: dir)
    let volumeA = FakeOutputVolume()
    let sinkA = FakeSink()
    let holdA = OtherAudioHold(
      dependencies: OtherAudioHold.Dependencies(
        effects: OtherAudioEffects(volume: volumeA, media: FakeMedia()),
        defaultOutputDeviceID: { 7 },
        store: storeA, telemetry: sinkA, log: { _ in }, nowMicros: { 0 },
        sleep: { _ in }, pid: 101, isProcessAlive: { _ in false }))

    let storeB = OtherAudioHoldStore(directory: dir)
    let volumeB = FakeOutputVolume()
    let sinkB = FakeSink()
    let holdB = OtherAudioHold(
      dependencies: OtherAudioHold.Dependencies(
        effects: OtherAudioEffects(volume: volumeB, media: FakeMedia()),
        defaultOutputDeviceID: { 7 },
        store: storeB, telemetry: sinkB, log: { _ in }, nowMicros: { 0 },
        sleep: { _ in }, pid: 102, isProcessAlive: { _ in true }))

    holdA.handle(.recording, backend: .parakeet, mode: .turnDown, startDelay: 0, takeID: "tA")
    await awaitApplyCompletion(holdA.pendingApplyForTesting)
    #expect(storeA.hasSpeakerLease)
    #expect(volumeA.volume == 0.25)

    // Simulate OS setter returning true asynchronously while hardware still reads 0.25 on restore.
    volumeA.simulateUnconfirmedReadBack = true

    // Process B sees .speaker.lock held and skips speaker modification while allowing dictation.
    holdB.handle(.recording, backend: .parakeet, mode: .turnDown, startDelay: 0, takeID: "tB")
    await awaitApplyCompletion(holdB.pendingApplyForTesting)
    #expect(volumeB.writes.isEmpty)
    #expect(sinkB.summaries.last?.failure == "cross_process_owned")

    // Process A stops: setter returns true while fake hardware still reads 0.5 -> unconfirmed!
    holdA.handle(.transcribing, backend: .parakeet, mode: .nothing, startDelay: 0)
    await Rig.waitUntilGateIdle(holdA)
    #expect(
      storeA.hasSpeakerLease, "lease must remain held when read-back did not confirm original")

    // Process B STILL cannot acquire while unconfirmed A stays alive.
    holdB.handle(.recording, backend: .parakeet, mode: .turnDown, startDelay: 0, takeID: "tB2")
    await awaitApplyCompletion(holdB.pendingApplyForTesting)
    #expect(volumeB.writes.isEmpty)

    // Confirmed restore releases lease so a second process can run.
    let dirConfirmed = TestTemporaryDirectory.url.appendingPathComponent(
      "other-audio-lease-ok-\(UUID().uuidString)", isDirectory: true)
    let storeC = OtherAudioHoldStore(directory: dirConfirmed)
    let volumeC = FakeOutputVolume()
    let holdC = OtherAudioHold(
      dependencies: OtherAudioHold.Dependencies(
        effects: OtherAudioEffects(volume: volumeC, media: FakeMedia()),
        defaultOutputDeviceID: { 7 },
        store: storeC, telemetry: FakeSink(), log: { _ in }, nowMicros: { 0 },
        sleep: { _ in }, pid: 103, isProcessAlive: { _ in false }))
    holdC.handle(.recording, backend: .parakeet, mode: .turnDown, startDelay: 0)
    await awaitApplyCompletion(holdC.pendingApplyForTesting)
    holdC.handle(.transcribing, backend: .parakeet, mode: .nothing, startDelay: 0)
    await Rig.waitUntilGateIdle(holdC)
    #expect(!storeC.hasSpeakerLease, "confirmed restore releases .speaker.lock once idle")
  }

  @Test(
    "Batch of 120 dead-PID orphans pumps iteratively, keeps gate continuous, and ignores repeated adoptOrphans"
  )
  func largeOrphanBatchAndRepeatedAdopt() async {
    let dir = TestTemporaryDirectory.url.appendingPathComponent(
      "other-audio-batch-\(UUID().uuidString)", isDirectory: true)
    do {
      let writer = OtherAudioHoldStore(directory: dir)
      for i in 0..<120 {
        let r = OtherAudioHoldRecord(
          id: UUID(), pid: 9000 + Int32(i), mode: "turnDown", createdAt: Date(),
          original: OutputVolumeSnapshot(deviceUID: "out-7", volume: 0.5, muted: false),
          intendedVolume: 0.25, volume: .applied, mute: .notApplied, appliedVolume: 0.25,
          media: .nothingPaused)
        try! writer.write(r)
      }
    }
    let vol = FakeOutputVolume()
    vol.volume = 0.25
    let store = OtherAudioHoldStore(directory: dir)
    let hold = OtherAudioHold(
      dependencies: OtherAudioHold.Dependencies(
        effects: OtherAudioEffects(volume: vol, media: FakeMedia()),
        defaultOutputDeviceID: { 7 },
        store: store, telemetry: FakeSink(), log: { _ in }, nowMicros: { 0 },
        sleep: { _ in }, pid: 1, isProcessAlive: { _ in false }))
    hold.adoptOrphans()
    // Calling adoptOrphans again while claiming/pumping must be a safe no-op.
    hold.adoptOrphans()
    await Rig.waitUntilGateIdle(hold)
    #expect(store.readAll().isEmpty)
    #expect(vol.volume == 0.5)
    #expect(!store.hasSpeakerLease)
  }

  @Test(
    "Meeting timeout abandons stalled .reading probe without touching disk record, but refuses active .writing"
  )
  func meetingAbandonsReadingAndRefusesWriting() async {
    // 1. Stalled .reading -> abandoned at timeout -> returns true, preserves .applied on disk, holds deferredBegin.
    let rig = Rig()
    rig.volume.offMain = true
    await rig.start(.turnDown)
    #expect(rig.volume.volume == 0.25)

    let enteredRead = DispatchSemaphore(value: 0)
    let releaseRead = DispatchSemaphore(value: 0)
    let rigBacking = rig.volume.backing
    rig.volume.onReadVolume = {
      rigBacking.withLock { $0.onReadVolume = nil }
      enteredRead.signal()
      _ = releaseRead.wait(timeout: .now() + .seconds(3))
    }

    let admitted = await rig.hold.meetingRecordingWillStart(timeout: .milliseconds(60))
    #expect(admitted, "stalled .reading must abandon within timeout so meeting can start")
    #expect(rig.hold.isGateOpenForTesting, "gate remains held while abandoned worker is parked")

    // New dictation starting while abandoned worker is parked defers speaker edit cleanly.
    rig.hold.handle(.recording, backend: .parakeet, mode: .mute, startDelay: 0, takeID: "tDeferred")
    #expect(rig.hold.pendingApplyForTesting == nil)

    // Repeated meeting check while already abandoned admits cleanly without reopening stalled probe.
    let retried = await rig.hold.meetingRecordingWillStart(timeout: .milliseconds(60))
    #expect(retried)

    // Worker returns late (even with device gone): persisted .applied record must remain untouched!
    rig.volume.present = false
    releaseRead.signal()
    await rig.waitUntilGateIdle()
    let surviving = rig.records()
    #expect(surviving.count == 1)
    #expect(surviving.first?.volume == .applied)

    // 2. Active .writing -> returns false (.finishDictationFirst).
    let writeRig = Rig()
    writeRig.volume.offMain = true
    await writeRig.start(.turnDown)
    let enteredWrite = DispatchSemaphore(value: 0)
    let releaseWrite = DispatchSemaphore(value: 0)
    writeRig.volume.onWrite = {
      enteredWrite.signal()
      _ = releaseWrite.wait(timeout: .now() + .seconds(3))
    }
    let refused = await writeRig.hold.meetingRecordingWillStart(timeout: .milliseconds(60))
    #expect(!refused, "active Hardware .writing must refuse meeting admission")
    releaseWrite.signal()
    await writeRig.waitUntilGateIdle()
    #expect(writeRig.volume.volume == 0.5)
  }

  @Test(
    "Confirmed quit waits cleanly up to deadline and expired deadline/claim dispatches zero fresh HAL work"
  )
  func confirmedQuitWaitAndExpiry() async {
    let rig = Rig()
    rig.volume.offMain = true
    await rig.start(.turnDown)

    let nowInstant = ContinuousClock.now
    let releaseSleep = AsyncStream<Void>.makeStream()
    let quitHold = OtherAudioHold(
      dependencies: OtherAudioHold.Dependencies(
        effects: OtherAudioEffects(volume: rig.volume, media: rig.media),
        defaultOutputDeviceID: { 7 },
        store: rig.store, telemetry: rig.sink, log: { _ in }, nowMicros: { 0 },
        sleep: { _ in }, pid: 4242, isProcessAlive: { _ in false },
        quitSleep: { _ in for await _ in releaseSleep.stream { break } }))
    // Expired deadline right at entry: starts zero HAL restore, keeps record on disk.
    var expiredReplied = false
    let syncProceed = quitHold.confirmedQuit(
      until: nowInstant, now: { nowInstant },
      reply: { _ in expiredReplied = true })
    #expect(syncProceed)
    #expect(!expiredReplied)

    // Active restore completing before deadline replies once.
    let rig2 = Rig()
    rig2.volume.offMain = true
    await rig2.start(.turnDown)
    let entered = DispatchSemaphore(value: 0)
    let releaseRead = DispatchSemaphore(value: 0)
    let vol2Backing = rig2.volume.backing
    rig2.volume.onReadVolume = {
      vol2Backing.withLock { $0.onReadVolume = nil }
      entered.signal()
      _ = releaseRead.wait(timeout: .now() + .seconds(2))
    }
    var asyncProceed: Bool?
    let waitSignal = HoldTestSignal()
    let futureDeadline = ContinuousClock.now + .seconds(10)
    let immediate = rig2.hold.confirmedQuit(until: futureDeadline) { proceed in
      asyncProceed = proceed
      waitSignal.signal()
    }
    #expect(!immediate)
    #expect(await Rig.awaitSemaphore(entered))
    releaseRead.signal()
    #expect(await waitSignal.wait())
    #expect(asyncProceed == true)
    #expect(rig2.volume.volume == 0.5)
    #expect(rig2.records().isEmpty)
  }

  @Test(
    "Orphan media resume keeps meetingRecordingWillStart waiting even after properties finished")
  func orphanMediaResumeHoldsMeeting() async {
    let dir = TestTemporaryDirectory.url.appendingPathComponent(
      "other-audio-orphan-media-\(UUID().uuidString)", isDirectory: true)
    do {
      let writer = OtherAudioHoldStore(directory: dir)
      let r = OtherAudioHoldRecord(
        id: UUID(), pid: 8888, mode: "pauseMusic", createdAt: Date(),
        original: OutputVolumeSnapshot(deviceUID: "out-7", volume: 0.5, muted: false),
        volume: .notApplied, mute: .notApplied, media: .pending,
        pausedTargets: ["com.apple.Music"])
      try! writer.write(r)
    }

    @MainActor final class SlowOrphanMedia: MediaPlaybackControlling {
      var completion: (@MainActor (MediaResumeOutcome) -> Void)?
      func pause(holdID: UUID, completion: @escaping @MainActor (MediaPauseOutcome) -> Void) {
        completion(.nothingPlaying)
      }
      func resume(holdID: UUID, completion: @escaping @MainActor (MediaResumeOutcome) -> Void) {
        completion(.nothingToResume)
      }
      func resumeOrphan(
        holdID: UUID, targets: [String],
        completion: @escaping @MainActor (MediaResumeOutcome) -> Void
      ) {
        self.completion = completion
      }
      func preflightConsent(completion: @escaping @MainActor (Bool) -> Void) { completion(true) }
    }

    let media = SlowOrphanMedia()
    let store = OtherAudioHoldStore(directory: dir)
    let hold = OtherAudioHold(
      dependencies: OtherAudioHold.Dependencies(
        effects: OtherAudioEffects(volume: FakeOutputVolume(), media: media),
        defaultOutputDeviceID: { 7 },
        store: store, telemetry: FakeSink(), log: { _ in }, nowMicros: { 0 },
        sleep: { _ in }, pid: 1, isProcessAlive: { _ in false }))
    hold.adoptOrphans()
    await Rig.waitUntilGateIdle(hold)
    let blocked = await hold.meetingRecordingWillStart(timeout: .milliseconds(50))
    #expect(!blocked, "pending orphan media resume must hold meeting start")
    media.completion?(.resumed)
    let admitted = await hold.meetingRecordingWillStart(timeout: .milliseconds(50))
    #expect(admitted)
  }

  @Test(
    "R1-1/R1-4: unconfirmed post-write restore keeps recovery record on disk; unresolved live hold keeps speaker lease"
  )
  func unconfirmedRestoreKeepsDiskRecordAndUnresolvedKeepsLease() async {
    let dir = TestTemporaryDirectory.url.appendingPathComponent(
      "other-audio-r1-1-\(UUID().uuidString)", isDirectory: true)
    let store = OtherAudioHoldStore(directory: dir)
    let volume = FakeOutputVolume()
    let hold = OtherAudioHold(
      dependencies: OtherAudioHold.Dependencies(
        effects: OtherAudioEffects(volume: volume, media: FakeMedia()),
        defaultOutputDeviceID: { 7 },
        store: store, telemetry: FakeSink(), log: { _ in }, nowMicros: { 0 },
        sleep: { _ in }, pid: 201, isProcessAlive: { _ in false }))

    hold.handle(.recording, backend: .parakeet, mode: .turnDown, startDelay: 0, takeID: "r1-1")
    await awaitApplyCompletion(hold.pendingApplyForTesting)
    volume.simulateUnconfirmedReadBack = true
    hold.handle(.transcribing, backend: .parakeet, mode: .nothing, startDelay: 0)
    await Rig.waitUntilGateIdle(hold)

    let surviving = store.readAll()
    #expect(surviving.count == 1)
    #expect(surviving.first?.volume == .applied, "recovery record stays persisted until confirmed")
    #expect(store.hasSpeakerLease)

    // Unresolved live hold (read-back failed on initial apply) must keep speaker lease too (R1-4).
    let dirUnconfirmed = TestTemporaryDirectory.url.appendingPathComponent(
      "other-audio-r1-4-\(UUID().uuidString)", isDirectory: true)
    let storeUnconfirmed = OtherAudioHoldStore(directory: dirUnconfirmed)
    let volUnconfirmed = FakeOutputVolume()
    volUnconfirmed.unreadableAfterWrite = true
    let holdUnconfirmed = OtherAudioHold(
      dependencies: OtherAudioHold.Dependencies(
        effects: OtherAudioEffects(volume: volUnconfirmed, media: FakeMedia()),
        defaultOutputDeviceID: { 7 },
        store: storeUnconfirmed, telemetry: FakeSink(), log: { _ in }, nowMicros: { 0 },
        sleep: { _ in }, pid: 202, isProcessAlive: { _ in false }))
    holdUnconfirmed.handle(.recording, backend: .parakeet, mode: .turnDown, startDelay: 0)
    await awaitApplyCompletion(holdUnconfirmed.pendingApplyForTesting)
    holdUnconfirmed.handle(.transcribing, backend: .parakeet, mode: .nothing, startDelay: 0)
    await Rig.waitUntilGateIdle(holdUnconfirmed)
    #expect(
      storeUnconfirmed.hasSpeakerLease, "unresolved live apply keeps cross-process speaker lease")
  }

  @Test(
    "R1-2/R2-1: unconfirmed restore cancels its own stop cue without cancelling a later healthy take's cue"
  )
  func failedRestoreDoesNotCancelNextTakeStopCue() async throws {
    let rig = Rig()
    rig.volume.offMain = true
    await rig.start(.turnDown)
    rig.volume.present = false
    let failedStopSubmitted = OSAllocatedUnfairLock(initialState: false)
    let failedStopCancelled = OSAllocatedUnfairLock(initialState: false)
    rig.stop()
    let failedGate = try #require(rig.hold.outputRestoreGate)
    failedGate.onRestore(
      submit: { failedStopSubmitted.withLock { $0 = true } },
      cancel: { failedStopCancelled.withLock { $0 = true } })
    await rig.waitUntilGateIdle()
    #expect(!failedStopSubmitted.withLock { $0 })
    #expect(failedStopCancelled.withLock { $0 }, "unconfirmed take 1 must cancel its own gated cue")

    // Reconnect speaker for take 2: its stop cue gated on outputRestoreGate must still submit.
    rig.volume.present = true
    await rig.start(.turnDown)
    let stopCueSubmitted = OSAllocatedUnfairLock(initialState: false)
    let stopCueCancelled = OSAllocatedUnfairLock(initialState: false)
    rig.stop()
    let gate = try #require(rig.hold.outputRestoreGate)
    gate.onRestore(
      submit: { stopCueSubmitted.withLock { $0 = true } },
      cancel: { stopCueCancelled.withLock { $0 = true } })
    await rig.waitUntilGateIdle()
    #expect(stopCueSubmitted.withLock { $0 })
    #expect(!stopCueCancelled.withLock { $0 })
  }

  @Test(
    "R1-3/R1-5: contended launch retries orphan adoption on next dictation; unwritable lease blocks edits"
  )
  func contendedAdoptRetriesOnNextTakeAndMissingLeaseBlocksWrites() async {
    let dir = TestTemporaryDirectory.url.appendingPathComponent(
      "other-audio-r1-3-\(UUID().uuidString)", isDirectory: true)
    // Dead orphan sits on disk while process A temporarily holds .speaker.lock.
    do {
      let writer = OtherAudioHoldStore(directory: dir)
      let orphan = OtherAudioHoldRecord(
        id: UUID(), pid: 9998, mode: "turnDown", createdAt: Date(),
        original: OutputVolumeSnapshot(deviceUID: "out-7", volume: 0.5, muted: false),
        intendedVolume: 0.25, volume: .applied, mute: .notApplied, appliedVolume: 0.25,
        media: .nothingPaused)
      try! writer.write(orphan)
    }

    let storeHolder = OtherAudioHoldStore(directory: dir)
    #expect(storeHolder.tryAcquireSpeakerLease() == .acquired)

    let volB = FakeOutputVolume()
    volB.volume = 0.25
    let storeB = OtherAudioHoldStore(directory: dir)
    let holdB = OtherAudioHold(
      dependencies: OtherAudioHold.Dependencies(
        effects: OtherAudioEffects(volume: volB, media: FakeMedia()),
        defaultOutputDeviceID: { 7 },
        store: storeB, telemetry: FakeSink(), log: { _ in }, nowMicros: { 0 },
        sleep: { _ in }, pid: 302, isProcessAlive: { _ in false }))

    // Contended adopt defers without losing retry obligation.
    holdB.adoptOrphans()
    await Rig.waitUntilGateIdle(holdB)
    #expect(volB.volume == 0.25)

    // Next dictation on B while A STILL holds lock: retried adopt sees contention and MUST NOT
    // queue deferredBegin even if A releases right before MainActor processes callback (R2-2).
    #expect(storeHolder.tryAcquireSpeakerLease() == .acquired)
    let sinkB = FakeSink()
    let volB2 = FakeOutputVolume()
    volB2.volume = 0.25
    let holdB2 = OtherAudioHold(
      dependencies: OtherAudioHold.Dependencies(
        effects: OtherAudioEffects(volume: volB2, media: FakeMedia()),
        defaultOutputDeviceID: { 7 },
        store: OtherAudioHoldStore(directory: dir), telemetry: sinkB, log: { _ in },
        nowMicros: { 0 }, sleep: { _ in }, pid: 304, isProcessAlive: { _ in false }))
    holdB2.adoptOrphans()
    await Rig.waitUntilGateIdle(holdB2)
    holdB2.handle(.recording, backend: .parakeet, mode: .turnDown, startDelay: 0, takeID: "r2-2a")
    // Contended retry must skip speaker edit cleanly when deferred without ducking 0.25 again.
    await Rig.waitUntilGateIdle(holdB2)
    await awaitApplyCompletion(holdB2.pendingApplyForTesting)
    #expect(volB2.writes.isEmpty)
    #expect(sinkB.summaries.last?.failure == "cross_process_owned")
    storeHolder.releaseSpeakerLeaseIfHeld()

    // Once contending owner has released, the next dictation runs adoptOrphans FIRST and restores 0.5 before ducking.
    holdB2.handle(.recording, backend: .parakeet, mode: .turnDown, startDelay: 0, takeID: "r2-2b")
    await Rig.waitUntilGateIdle(holdB2)
    await awaitApplyCompletion(holdB2.pendingApplyForTesting)
    #expect(volB2.writes.first == "volume=0.5")
    #expect(volB2.volume == 0.25)

    // R1-5: directory squatting .speaker.lock blocks speaker edits even when JSON store is writable.
    let dirBlocked = TestTemporaryDirectory.url.appendingPathComponent(
      "other-audio-r1-5-\(UUID().uuidString)", isDirectory: true)
    let storeBlocked = OtherAudioHoldStore(directory: dirBlocked)
    try! FileManager.default.createDirectory(
      at: dirBlocked.appendingPathComponent(".speaker.lock"), withIntermediateDirectories: false)
    let volBlocked = FakeOutputVolume()
    let sinkBlocked = FakeSink()
    let holdBlocked = OtherAudioHold(
      dependencies: OtherAudioHold.Dependencies(
        effects: OtherAudioEffects(volume: volBlocked, media: FakeMedia()),
        defaultOutputDeviceID: { 7 },
        store: storeBlocked, telemetry: sinkBlocked, log: { _ in }, nowMicros: { 0 },
        sleep: { _ in }, pid: 303, isProcessAlive: { _ in false }))
    holdBlocked.handle(.recording, backend: .parakeet, mode: .mute, startDelay: 0)
    await awaitApplyCompletion(holdBlocked.pendingApplyForTesting)
    #expect(volBlocked.writes.isEmpty)
    #expect(sinkBlocked.summaries.last?.failure == "record_failed")
  }
}

/// A one-shot signal with a deadline fallback; the subject's own signal decides success.
@MainActor
private final class HoldTestSignal {
  private var signalled = false
  private var continuation: CheckedContinuation<Bool, Never>?
  private var deadline: Task<Void, Never>?

  func signal() {
    signalled = true
    finish(true)
  }

  func wait() async -> Bool {
    if signalled { return true }
    return await withCheckedContinuation { continuation in
      self.continuation = continuation
      deadline = Task { @MainActor [weak self] in
        // Deadline fallback; the subject's signal decides success. (settle: bounded wait)
        try? await Task.sleep(for: .seconds(2))
        self?.finish(false)
      }
    }
  }

  private func finish(_ result: Bool) {
    guard let continuation else { return }
    self.continuation = nil
    deadline?.cancel()
    deadline = nil
    continuation.resume(returning: result)
  }
}

/// Awaits the hold's delayed apply task to completion (bounded), so a row never
/// guesses with yields.
@MainActor
private func awaitApplyCompletion(_ task: Task<Void, Never>?) async {
  guard let task else { return }
  let completed = HoldTestSignal()
  Task { @MainActor in
    await task.value
    completed.signal()
  }
  #expect(await completed.wait(), "The scheduled apply task did not finish")
}

#if DEBUG
  /// #3972 R10, R28: when these fail, a dictation during a meeting turns down, mutes or pauses
  /// the call the meeting is recording, or a meeting starts while a paused player is still
  /// coming back.
  @MainActor
  @Suite("Other audio hold with EnviousMeet", .tags(.productOutcome), .timeLimit(.minutes(1)))
  struct OtherAudioHoldMeetingTests {
    @Test("while a meeting captures, a new dictation changes nothing the Mac plays")
    func meetingSuppressesNewHold() async {
      let rig = Rig()
      rig.meeting.capturing = true
      await rig.start(.turnDown)
      #expect(rig.volume.writes.isEmpty)
      #expect(rig.records().isEmpty)
      #expect(rig.logBox.lines.contains { $0.contains("reason=meeting_recording") })
      rig.stop()
      // Ordinary behaviour returns once the meeting ends.
      rig.meeting.capturing = false
      await rig.start(.turnDown)
      #expect(rig.volume.writes == ["volume=0.25"])
      rig.stop()
    }

    @Test("a hold still waiting for its start cue never lands once a meeting started")
    func delayedApplyRechecksMeeting() async {
      let rig = Rig()
      rig.delayGate.arm()
      rig.hold.handle(.recording, backend: .parakeet, mode: .mute, startDelay: 0.5)
      #expect(await rig.delayGate.entered.wait())
      rig.meeting.capturing = true
      rig.delayGate.release()
      await awaitApplyCompletion(rig.hold.pendingApplyForTesting)
      #expect(rig.volume.writes.isEmpty)
      #expect(rig.volume.muted == false)
      #expect(rig.records().isEmpty)
    }

    @Test("a meeting start ends an open hold at once, restoring the volume")
    func meetingStartEndsOpenHold() async {
      let rig = Rig()
      await rig.start(.turnDown)
      #expect(rig.volume.volume == 0.25)
      let settled = await rig.hold.meetingRecordingWillStart()
      #expect(settled)
      #expect(rig.volume.volume == 0.5)
      #expect(rig.records().isEmpty)
    }

    @Test("a paused player that resumes in time lets the meeting start")
    func lateResumeSettles() async {
      let rig = Rig()
      rig.media.deliverPauseImmediately = false
      rig.media.resumeOutcome = .resumed
      await rig.start(.pauseMusic)
      let start = Task { await rig.hold.meetingRecordingWillStart(timeout: .seconds(30)) }
      // The resume queued behind the unanswered pause is what the meeting waits for.
      await Self.waitForWaiter(rig)
      rig.media.completeQueuedPause(with: .paused(targets: ["com.apple.Music"]))
      #expect(await start.value)
      #expect(rig.hold.mediaSettleWaiterCountForTesting == 0)
    }

    @Test("a resume that does not settle in time refuses the start, and a retry waits again")
    func unsettledResumeTimesOut() async {
      let rig = Rig()
      rig.media.deliverPauseImmediately = false
      await rig.start(.pauseMusic)
      #expect(await rig.hold.meetingRecordingWillStart(timeout: .milliseconds(20)) == false)
      #expect(rig.hold.mediaSettleWaiterCountForTesting == 0)
      // A second attempt is its own wait, released by the late settlement.
      let retry = Task { await rig.hold.meetingRecordingWillStart(timeout: .seconds(30)) }
      await Self.waitForWaiter(rig)
      rig.media.completeQueuedPause(with: .paused(targets: ["com.apple.Music"]))
      #expect(await retry.value)
    }

    @Test("a cancelled start stops waiting at once and leaves no waiter")
    func cancelledWaitReturns() async {
      let rig = Rig()
      rig.media.deliverPauseImmediately = false
      await rig.start(.pauseMusic)
      let start = Task { await rig.hold.meetingRecordingWillStart(timeout: .seconds(30)) }
      await Self.waitForWaiter(rig)
      start.cancel()
      #expect(await start.value == false)
      #expect(rig.hold.mediaSettleWaiterCountForTesting == 0)
      rig.media.completeQueuedPause(with: .paused(targets: ["com.apple.Music"]))
    }

    /// Waits until the meeting's wait is registered. A yield, not a clock: the registration is
    /// synchronous once the task runs; bounded so a regression fails instead of hanging.
    private static func waitForWaiter(
      _ rig: Rig, sourceLocation: SourceLocation = #_sourceLocation
    ) async {
      for _ in 0..<1_000 where rig.hold.mediaSettleWaiterCountForTesting == 0 {
        await Task.yield()
      }
      #expect(rig.hold.mediaSettleWaiterCountForTesting == 1, sourceLocation: sourceLocation)
    }
  }
#endif
