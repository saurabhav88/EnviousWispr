@preconcurrency import AVFoundation
import EnviousWisprCore
import Foundation
import os

/// A blocked output route can hold one preparation indefinitely. Keep the old audible graph
/// independent and hold its slot, or a retiring graph's slot, until all native teardown finishes.
@MainActor
final class MeetingPlaybackDevice {
  static let shared = MeetingPlaybackDevice()
  private weak var waiting: MeetingPlaybackEngineOutput?
  private var preparing = false
  private var allocated = 0

  fileprivate func request(_ output: MeetingPlaybackEngineOutput) {
    waiting = output
    admit()
  }

  fileprivate func cancel(_ output: MeetingPlaybackEngineOutput) {
    if waiting === output { waiting = nil }
  }

  fileprivate func prepared() {
    preparing = false
    admit()
  }

  fileprivate func released() {
    allocated -= 1
    admit()
  }

  private func admit() {
    guard !preparing, allocated < 2, let next = waiting else { return }
    waiting = nil
    preparing = true
    allocated += 1
    next.open()
  }
}

/// Real playback output backed by per-session serial worker isolation.
@MainActor
final class MeetingPlaybackEngineOutput: MeetingPlaybackOutput {
  private let device: MeetingPlaybackDevice
  private let makeGraph: @Sendable () throws -> any MeetingPlaybackGraph
  private var ready: (@MainActor (Bool) -> Void)?
  private var rate: Float = 1
  private nonisolated let stateBox = OSAllocatedUnfairLock<
    (session: PlaybackDeviceSession?, implicitSilence: (@Sendable () -> Void)?)
  >(initialState: (nil, nil))

  private var session: PlaybackDeviceSession? {
    get { stateBox.withLock { $0.session } }
    set { stateBox.withLock { $0.session = newValue } }
  }

  init(
    device: MeetingPlaybackDevice = .shared,
    makeGraph: @escaping @Sendable () throws -> any MeetingPlaybackGraph = {
      try NativePlaybackGraph()
    }
  ) {
    self.device = device
    self.makeGraph = makeGraph
  }

  deinit {
    let (session, implicitSilence) = stateBox.withLock { state in
      defer { state = (nil, nil) }
      return state
    }
    if let session {
      if session.retire({
        implicitSilence?()
      }) {
        implicitSilence?()
      }
    } else {
      implicitSilence?()
    }
  }

  nonisolated func installImplicitSilence(_ onSilence: @escaping @Sendable () -> Void) -> Bool {
    stateBox.withLock { $0.implicitSilence = onSilence }
    return true
  }

  func start(_ ready: @escaping @MainActor (Bool) -> Void) {
    if let session {
      session.transport(playing: true, completed: ready)
      return
    }
    self.ready = ready
    device.request(self)
  }

  fileprivate func open() {
    let next = PlaybackDeviceSession()
    session = next
    next.prepare(makeGraph, released: { [device] in device.released() }) {
      [weak self, device] ok in
      if let self, session === next {
        let callback = ready
        ready = nil
        if ok {
          next.setRate(rate)
        } else {
          // Clear and retire failed opens immediately so slot accounting never leaks even if
          // a caller releases the output before calling stop().
          self.session = nil
          let implicit = stateBox.withLock { state -> (@Sendable () -> Void)? in
            defer { state.implicitSilence = nil }
            return state.implicitSilence
          }
          if next.retire({ implicit?() }) {
            implicit?()
          }
        }
        callback?(ok)
      }
      device.prepared()
    }
  }

  func activate(_ ready: @escaping @MainActor (Bool) -> Void) {
    guard let session else {
      ready(false)
      return
    }
    session.activate(ready)
  }

  func flush(_ resumed: @escaping @MainActor (Bool) -> Void) {
    guard let session else {
      resumed(false)
      return
    }
    session.transport(playing: true, completed: resumed)
  }

  func suspend() {
    session?.transport(playing: false, completed: { _ in })
  }

  func enqueue(_ samples: [Float], played: @escaping @MainActor () -> Void) {
    session?.enqueue(samples, played: played)
  }

  func setRate(_ rate: Float) {
    self.rate = rate
    session?.setRate(rate)
  }

  func stop(_ silenced: @escaping @MainActor () -> Void) {
    device.cancel(self)
    ready = nil
    let activeSession = stateBox.withLock { state -> PlaybackDeviceSession? in
      let current = state.session
      state.session = nil
      state.implicitSilence = nil
      return current
    }
    guard let activeSession else {
      silenced()
      return
    }
    let calledSynchronously = activeSession.retire {
      DispatchQueue.main.async { silenced() }
    }
    if calledSynchronously {
      // Blocked make() never constructed or emitted audio; silence already holds immediately.
      silenced()
    }
  }
}

/// Native state is queue-confined. A short lock protects only pending commands and is never
/// held across a native call. Repeated scrubs/rate changes retain one drain, including if stuck.
private final class PlaybackDeviceSession: @unchecked Sendable {
  private struct Work {
    var generation = 0
    var transport: (playing: Bool, completed: @MainActor (Bool) -> Void)?
    var activate: (@MainActor (Bool) -> Void)?
    var rate: Float?
    var windows: [([Float], @MainActor () -> Void)] = []
    var silenced: (@Sendable () -> Void)?
    var prepared = false
    var retiring = false
    var scheduled = false
    var slotReleased = false
  }

  private let work = OSAllocatedUnfairLock(initialState: Work())
  private let queue = DispatchQueue(
    label: "com.enviouswispr.history.playback", qos: .userInitiated)
  private var graph: (any MeetingPlaybackGraph)?
  private var released: (@MainActor () -> Void)?

  func prepare(
    _ make: @escaping @Sendable () throws -> any MeetingPlaybackGraph,
    released: @escaping @MainActor () -> Void,
    ready: @escaping @MainActor (Bool) -> Void
  ) {
    queue.async { [self] in
      self.released = released
      let shouldOpen = work.withLock { !$0.retiring }
      let created = shouldOpen ? (try? make()) : nil
      let retiredWhileOpening = work.withLock { state -> Bool in
        state.prepared = true
        if !state.retiring {
          self.graph = created
          return false
        }
        return true
      }
      if retiredWhileOpening {
        DispatchQueue.main.async { ready(false) }
        created?.silence()
        created?.tearDown()
        releaseSlotOnce()
      } else {
        let ok = created != nil
        DispatchQueue.main.async { ready(ok) }
      }
    }
  }

  func activate(_ completed: @escaping @MainActor (Bool) -> Void) {
    let scheduled = update { $0.activate = completed }
    if !scheduled && work.withLock({ $0.retiring }) {
      DispatchQueue.main.async { completed(false) }
    }
  }

  func enqueue(_ samples: [Float], played: @escaping @MainActor () -> Void) {
    update { $0.windows.append((samples, played)) }
  }

  func setRate(_ rate: Float) { update { $0.rate = rate } }

  func transport(playing: Bool, completed: @escaping @MainActor (Bool) -> Void) {
    let scheduled = update {
      $0.generation += 1
      $0.windows.removeAll()
      $0.transport = (playing, completed)
    }
    if !scheduled && work.withLock({ $0.retiring }) {
      DispatchQueue.main.async { completed(false) }
    }
  }

  /// Marks the session retiring. Returns `true` when `make()` had not yet completed, meaning no
  /// audio graph or queued buffers ever existed and silence is already guaranteed immediately
  /// without calling `silenced` asynchronously (`prepare` will clean up and release the slot).
  @discardableResult
  func retire(_ silenced: @escaping @Sendable () -> Void) -> Bool {
    enum Action {
      case alreadyRetiring
      case alreadySilentBeforeOpen
      case drainOnWorker(shouldSchedule: Bool)
    }
    let action = work.withLock { state -> Action in
      guard !state.retiring else { return .alreadyRetiring }
      state.generation += 1
      state.windows.removeAll()
      state.retiring = true
      guard state.prepared else { return .alreadySilentBeforeOpen }
      state.silenced = silenced
      let shouldSchedule = !state.scheduled
      if shouldSchedule { state.scheduled = true }
      return .drainOnWorker(shouldSchedule: shouldSchedule)
    }
    switch action {
    case .alreadyRetiring:
      silenced()
      return false
    case .alreadySilentBeforeOpen:
      return true
    case .drainOnWorker(let shouldSchedule):
      if shouldSchedule { queue.async { [self] in drain() } }
      return false
    }
  }

  @discardableResult
  private func update(_ change: @Sendable (inout Work) -> Void) -> Bool {
    let schedule = work.withLock { state in
      guard !state.retiring else { return false }
      change(&state)
      guard !state.scheduled else { return false }
      state.scheduled = true
      return true
    }
    if schedule { queue.async { [self] in drain() } }
    return schedule
  }

  private func releaseSlotOnce() {
    let shouldRelease = work.withLock { state -> Bool in
      guard !state.slotReleased else { return false }
      state.slotReleased = true
      return true
    }
    if shouldRelease, let released {
      DispatchQueue.main.async { released() }
    }
  }

  private func drain() {
    while let next = work.withLock({ state -> Work? in
      guard
        state.transport != nil || state.activate != nil || state.rate != nil
          || !state.windows.isEmpty || state.silenced != nil
      else {
        state.scheduled = false
        return nil
      }
      let next = state
      state.transport = nil
      state.activate = nil
      state.rate = nil
      state.windows.removeAll()
      state.silenced = nil
      return next
    }) {
      if let silenced = next.silenced {
        graph?.silence()
        silenced()
        graph?.tearDown()
        graph = nil
        releaseSlotOnce()
        return
      }
      if let transport = next.transport {
        let ok = (try? graph?.transport(playing: transport.playing)) != nil
        DispatchQueue.main.async { transport.completed(ok) }
        if !ok { continue }
      }
      if let activate = next.activate {
        let ok = (try? graph?.activate()) != nil
        DispatchQueue.main.async { activate(ok) }
        if !ok { continue }
      }
      if let rate = next.rate { graph?.setRate(rate) }
      for (samples, played) in next.windows {
        guard work.withLock({ $0.generation == next.generation }) else { break }
        graph?.enqueue(samples, played: played)
      }
    }
  }
}

protocol MeetingPlaybackGraph: AnyObject {
  func setRate(_ rate: Float)
  func enqueue(_ samples: [Float], played: @escaping @MainActor () -> Void)
  func activate() throws
  func transport(playing: Bool) throws
  func silence()
  func tearDown()
}

/// All accesses, including construction and final release, are on the session's private queue.
private final class NativePlaybackGraph: MeetingPlaybackGraph {
  private let engine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  /// Converts to the device's sample rate before the speed changes (#5634). Fed at 16 kHz, the
  /// speed unit takes a little more than it plays on every pull and keeps the rest. Windows were
  /// then reported as heard ever earlier: by 0.13 s after 90 s at 1.25 times the speed.
  private let resampler = AVAudioMixerNode()
  /// Speed with the pitch kept (#3147 PR3), between the player and the mixer.
  private let timePitch = AVAudioUnitTimePitch()
  private let format = AVAudioFormat(
    commonFormat: .pcmFormatFloat32, sampleRate: MeetingAudioFormat.sampleRate, channels: 1,
    interleaved: false)!

  init() throws {
    engine.attach(player)
    engine.attach(resampler)
    engine.attach(timePitch)
    connectChain()
    engine.prepare()
    try engine.start()
    player.play()
  }

  private func connectChain() {
    let deviceRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
    let speedFormat =
      deviceRate > 0 ? AVAudioFormat(standardFormatWithSampleRate: deviceRate, channels: 1) : nil
    engine.connect(player, to: resampler, format: format)
    engine.connect(resampler, to: timePitch, format: speedFormat ?? format)
    engine.connect(timePitch, to: engine.mainMixerNode, format: speedFormat ?? format)
  }

  private func ensureRunningForPlayback() throws {
    let outputFormat = engine.outputNode.outputFormat(forBus: 0)
    let mixerFormat = engine.mainMixerNode.outputFormat(forBus: 0)
    let formatDrifted =
      outputFormat.channelCount == 0
      || mixerFormat.sampleRate != outputFormat.sampleRate
      || mixerFormat.channelCount != outputFormat.channelCount
    if !engine.isRunning || formatDrifted {
      if engine.isRunning { engine.stop() }
      engine.disconnectNodeOutput(player)
      engine.disconnectNodeOutput(resampler)
      engine.disconnectNodeOutput(timePitch)
      engine.disconnectNodeOutput(engine.mainMixerNode)
      connectChain()
      engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)
      engine.prepare()
      try engine.start()
    }
  }

  func setRate(_ rate: Float) { timePitch.rate = rate }

  func enqueue(_ samples: [Float], played: @escaping @MainActor () -> Void) {
    guard
      let buffer = AVAudioPCMBuffer(
        pcmFormat: format, frameCapacity: AVAudioFrameCount(max(1, samples.count)))
    else { return }
    buffer.frameLength = AVAudioFrameCount(samples.count)
    samples.withUnsafeBufferPointer { source in
      buffer.floatChannelData![0].update(from: source.baseAddress!, count: samples.count)
    }
    player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
      Task { @MainActor in played() }
    }
  }

  func silence() {
    player.stop()
    engine.stop()
  }

  func activate() throws {
    try ensureRunningForPlayback()
    player.play()
  }

  func transport(playing: Bool) throws {
    player.stop()
    if playing {
      try ensureRunningForPlayback()
      player.play()
    }
    // Pause / EOF keeps the engine running while `player.stop()` stops emission and flushes
    // queued audio, so Replay and Seek reuse the prepared graph without CoreAudio start/stop.
  }

  func tearDown() {
    engine.detach(player)
    engine.detach(resampler)
    engine.detach(timePitch)
  }
}
