import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprStorage
import Foundation
import os

/// Where meeting playback sends its audio (#3972 §3.8). One output per open meeting, separate
/// from capture and transcription: it never takes the engine lease or the microphone.
@MainActor
protocol MeetingPlaybackOutput: AnyObject {
  /// Requests a silent, prepared output. A native error reports false. Cancelled opens never report ready.
  func start(_ ready: @escaping @MainActor (Bool) -> Void)
  /// Revalidates/restarts the prepared output on its worker right before playback begins.
  func activate(_ ready: @escaping @MainActor (Bool) -> Void)
  /// Discards scheduled audio for an in-place seek, keeping the working device open.
  func flush(_ resumed: @escaping @MainActor (Bool) -> Void)
  /// Pauses the incumbent's audio emission while retaining its running engine for instant replay.
  func suspend()
  /// Plays `samples` (mono, `MeetingAudioFormat.sampleRate`) after everything already queued,
  /// and calls `played` once they have played. A call that arrives after `stop()` is ignored by
  /// the controller, which fences every completion by generation.
  func enqueue(_ samples: [Float], played: @escaping @MainActor () -> Void)
  /// Invalidates queued audio immediately. Calls back when the hardware has stopped emitting it.
  func stop(_ silenced: @escaping @MainActor () -> Void)
  /// Plays at `rate` times normal speed with the pitch kept (#3147 PR3); kept across stop and
  /// start. 1 is normal.
  func setRate(_ rate: Float)
  /// Connects implicit teardown (`deinit`) to the arbiter's `SilenceReceipt`. Returns true when
  /// the output will invoke `onSilence` itself on `deinit`.
  nonisolated func installImplicitSilence(_ onSilence: @escaping @Sendable () -> Void) -> Bool
}

extension MeetingPlaybackOutput {
  nonisolated func installImplicitSilence(_ onSilence: @escaping @Sendable () -> Void) -> Bool {
    false
  }
}

/// What a player reads (#3147): a meeting's track files on the meeting timeline, or one saved
/// dictation recording (AAC, 16 kHz mono).
enum PlaybackMedia: Sendable {
  case meeting(MeetingPlaybackController.TrackSources)
  /// #3147 PR4B: a meeting whose compacted copy is committed, opened through recovery's own
  /// authority (`MeetingTrackRecovery.recover(folder:inventory:identity:)`) off the main actor:
  /// the verified compacted files, or the complete verified originals when the copy is
  /// unusable. Never a per-file mix of the two.
  case compactedMeeting(folder: URL, inventory: MeetingCompressedInventory)
  case dictation(URL)
  /// #3147 PR3: an imported file's original, already opened by its owner (`ImportedSources`).
  case transcript(any PlaybackWindowAudio)
}

/// Opened audio that answers fixed windows of mono 16 kHz samples. Opened on the first window
/// (off the main actor) and reused; only one read is ever in flight per player.
protocol PlaybackWindowAudio: AnyObject, Sendable {
  /// `count` ms from `startMs`; silence past the end; throws when the audio can no longer be read.
  func window(startMs: Int, count: Int) throws -> [Float]
}

/// Which recording a player plays, so the shared now-playing owner can stop the right one.
enum PlaybackSourceID: Hashable, Sendable {
  case meeting(UUID)
  case dictation(UUID)
  /// #3147 PR3: an imported transcript's original file, by its History row id.
  case transcript(UUID)
}

/// Plays one meeting's kept audio on the meeting timeline (#3972 §3.8, C5 items 29-31): play,
/// pause, scrub and jump to a turn's time. Both tracks are mixed; a gap between segments plays
/// as silence. Audio is read in short windows through `MeetingTrackAudio` (only the files a
/// window touches are opened), never as one multi-hour array, and at most `windowsAhead` are
/// queued. Every seek, pause and stop starts a new generation, so a window or a completion
/// that belongs to an earlier one can never move the position or play stale audio.
@MainActor
@Observable
final class MeetingPlaybackController {
  enum State: Equatable {
    case idle
    case starting
    case playing
    case paused
    case finished
    /// The audio could not be read (deleted, moved or damaged); nothing more plays.
    case unavailable
  }

  private(set) var state: State = .idle
  /// Where playback is on the meeting timeline: the end of the last window that has played.
  private(set) var positionMs = 0
  /// A move of `positionMs` that was not hearing.
  struct Jump: Equatable {
    /// Only grows.
    var count: Int
    /// True for a seek: the queued sound was dropped and is read again from the new place.
    /// False when the next stretch in `ranges` follows: its sound was queued already, no gap.
    var refilled: Bool
  }
  /// Tells a jump from a window that was heard, which can move the position just as far
  /// (#5634). Set in the same turn as `positionMs`; for a reader outside, never read here.
  private(set) var jump = Jump(count: 0, refilled: false)
  /// Whether `positionMs` is a place the user chose: true once the recording has played or been
  /// moved. A player never played or moved has no real position (a note typed then gets no time).
  private(set) var hasPosition = false
  /// Window reads that came back after a seek, pause or stop and were dropped unplayed.
  private(set) var staleReadsDropped = 0
  let durationMs: Int
  /// The only stretches being played, in order (#5613: one speaker of an imported file). Nil,
  /// which is all EnviousMeet and History ever have, plays everything. Any pause, seek or skip
  /// ends it, and so does the end of the last stretch.
  private(set) var ranges: [Range<Int>]?

  /// #3147 PR4B: each track's files as a reader opens them (a compacted file with the
  /// recorder's frame count).
  typealias TrackSources = [MeetingTrackKind: [MeetingTrackAudio.SourceFile]]

  /// The recording this player plays, when it is known to the shared now-playing owner.
  let sourceID: PlaybackSourceID?

  @ObservationIgnored private let media: PlaybackMedia
  @ObservationIgnored private let output: MeetingPlaybackOutput
  @ObservationIgnored private let windowMs: Int
  /// A window lasts only an eighth of a second at 2x, and the next one is asked for once this one
  /// was heard, which the output tells about 0.1 s late. With two, a Mac that needed 60 ms more
  /// for the page and the read left gaps (M1 with a 4K picture: 1.75x for 2x, #5634).
  private static let windowsAhead = 4
  @ObservationIgnored private let read: Reader
  @ObservationIgnored private weak var arbiter: PlaybackArbiter?
  @ObservationIgnored private var audio: (any PlaybackWindowAudio)?
  @ObservationIgnored private var generation = 0
  @ObservationIgnored private var nextReadMs = 0
  /// The stretch in `ranges` the next read belongs to.
  @ObservationIgnored private var rangeIndex = 0
  @ObservationIgnored private var queued = 0
  @ObservationIgnored private var reading = false
  @ObservationIgnored private var waitingForFlush = false
  @ObservationIgnored private var ownsPreparedOutput = false
  @ObservationIgnored private var activeReceipt: PlaybackArbiter.SilenceReceipt?
  private nonisolated let deinitReceipt = OSAllocatedUnfairLock<
    (receipt: PlaybackArbiter.SilenceReceipt?, deferToOutput: Bool)
  >(initialState: (nil, false))
  nonisolated static let samplesPerMs = Int(MeetingAudioFormat.sampleRate) / 1_000

  /// Reads one window off the main actor: the audio (opened on the first window, then reused)
  /// and the samples. Replaceable so a test can decide which read lands first.
  typealias Reader =
    @Sendable (
      _ media: PlaybackMedia, _ loaded: (any PlaybackWindowAudio)?, _ startMs: Int, _ count: Int
    ) async throws -> (any PlaybackWindowAudio, [Float])

  nonisolated static let readWindow: Reader = { media, loaded, startMs, count in
    let audio = try loaded ?? open(media)
    return (audio, try audio.window(startMs: startMs, count: count))
  }

  init(
    media: PlaybackMedia, durationMs: Int, output: MeetingPlaybackOutput, windowMs: Int = 250,
    read: @escaping Reader = MeetingPlaybackController.readWindow,
    sourceID: PlaybackSourceID? = nil, arbiter: PlaybackArbiter? = nil
  ) {
    self.read = read
    self.media = media
    self.durationMs = max(0, durationMs)
    self.output = output
    self.windowMs = max(10, windowMs)
    self.sourceID = sourceID
    self.arbiter = arbiter
    if let sourceID { arbiter?.register(self, as: sourceID) }
  }

  deinit {
    let (receipt, deferredToOutput) = deinitReceipt.withLock { state in
      defer { state = (nil, false) }
      return state
    }
    guard let receipt else { return }
    if deferredToOutput {
      receipt.markImplicitDeinitStarted()
    } else {
      receipt.acknowledgeFromDeinit()
    }
  }

  /// A player for `source`'s files and length, known to the shared now-playing owner.
  convenience init(
    source: MeetingPlaybackSource, output: MeetingPlaybackOutput, meetingID: UUID? = nil,
    arbiter: PlaybackArbiter? = nil
  ) {
    self.init(
      media: source.media, durationMs: source.durationMs, output: output,
      sourceID: meetingID.map { .meeting($0) }, arbiter: arbiter)
  }

  /// The speeds a transcript's dock offers (#3147 PR3, the mock's menu).
  nonisolated static let playbackRates: [Float] = [0.75, 1, 1.25, 1.5, 2]

  /// The current speed; 1 for every player until a transcript's dock changes it.
  private(set) var playbackRate: Float = 1

  /// Sets the speed (one of `playbackRates`; anything else is ignored), kept across pause,
  /// stop and play. The position stays on the recording's own timeline.
  func setPlaybackRate(_ rate: Float) {
    guard Self.playbackRates.contains(rate) else { return }
    playbackRate = rate
    output.setRate(rate)
  }

  func play() {
    guard state != .starting, state != .playing, state != .unavailable, durationMs > 0 else { return }
    // #3147 PR4B / #4891: no start while files are switching or being deleted.
    if let sourceID, arbiter?.mayStart(sourceID) == false { return }
    if state == .finished { positionMs = 0 }
    generation += 1
    let attempt = generation
    state = .starting
    waitingForFlush = false
    if activeReceipt == nil, let arbiter {
      let receipt = arbiter.beginSession(for: self)
      activeReceipt = receipt
      let deferToOutput = output.installImplicitSilence { receipt.acknowledgeFromDeinit() }
      deinitReceipt.withLock { $0 = (receipt, deferToOutput) }
    }
    arbiter?.request(self)
    output.start { [weak self] ready in
      guard let self, generation == attempt, state == .starting else { return }
      guard ready else {
        becomeUnavailable()
        return
      }
      if let sourceID, arbiter?.mayStart(sourceID) == false {
        pause()
        return
      }
      let receipt = activeReceipt
      let finishStart = { @MainActor [weak self] in
        guard let self, generation == attempt, state == .starting else { return }
        if let sourceID, arbiter?.mayStart(sourceID) == false {
          pause()
          return
        }
        output.activate { [weak self] active in
          guard let self, generation == attempt, state == .starting else { return }
          guard active else {
            becomeUnavailable()
            return
          }
          if let sourceID, arbiter?.mayStart(sourceID) == false {
            pause()
            return
          }
          arbiter?.commitPlaying(self, receipt: receipt)
          hasPosition = true
          ownsPreparedOutput = true
          nextReadMs = positionMs
          state = .playing
          fill()
        }
      }
      if let arbiter {
        arbiter.handoff(to: self, currentReceipt: receipt, begin: finishStart)
      } else {
        finishStart()
      }
    }
  }

  /// Plays only `wanted` (stretches of the recording's timeline, in order), from the first one,
  /// then ends as the end of the recording does. The stretches are followed by the reads
  /// themselves: some windows are always queued ahead, so a page watching the position would hear
  /// about a boundary too late and let the next person be heard.
  func play(only wanted: [Range<Int>]) {
    let kept = wanted.map { $0.clamped(to: 0..<durationMs) }.filter { !$0.isEmpty }
    guard let first = kept.first else { return }
    move(toMs: first.lowerBound, ranges: kept)
    play()
    // Refused (its file is being deleted, or the output cannot start): a later Play is ordinary.
    if state != .starting, state != .playing { ranges = nil }
  }

  func pause() {
    guard state == .playing || state == .starting else { return }
    park(at: .paused)
  }

  /// Hardware work can outlive the user intent that requested it. Keep a healthy incumbent's
  /// engine running across Pause and EOF (flushing queued buffers) so Replay never has to wait
  /// behind a cancelled route open.
  private func park(at destination: State) {
    ranges = nil
    if ownsPreparedOutput {
      arbiter?.withdraw(self)
      generation += 1
      queued = 0
      output.suspend()
    } else {
      halt()
    }
    state = destination
  }

  /// A ready replacement can retire a paused graph held for replay as well as a playing one.
  func yieldToReplacement() {
    guard ownsPreparedOutput else { return }
    halt()
    if state != .finished { state = .paused }
  }

  /// Moves to `ms` (clamped to the meeting); playing goes on from there, paused stays paused.
  /// The end of the meeting is `.finished` in every state, so the next Play starts over.
  func seek(toMs ms: Int) { move(toMs: ms, ranges: nil) }

  /// `ranges` is set before the flush answers, so the first read after it already ends where
  /// the first stretch does.
  private func move(toMs ms: Int, ranges wanted: [Range<Int>]?) {
    guard state != .unavailable else { return }
    ranges = wanted
    rangeIndex = 0
    positionMs = min(max(0, ms), durationMs)
    jump = Jump(count: jump.count + 1, refilled: true)
    hasPosition = true
    guard positionMs < durationMs else {
      park(at: .finished)
      return
    }
    if state == .playing {
      generation += 1
      let attempt = generation
      queued = 0
      waitingForFlush = true
      nextReadMs = positionMs
      output.flush { [weak self] resumed in
        guard let self, generation == attempt, state == .playing else { return }
        waitingForFlush = false
        if resumed { fill() } else { becomeUnavailable() }
      }
    } else if state == .finished {
      state = .paused
    }
  }

  /// Ends playback and lets go of every file: the meeting closed, changed or lost its audio.
  func stop() {
    halt()
    audio = nil
    if state != .unavailable { state = .idle }
  }

  /// #3147: the recording is being deleted. Stops at once, lets go of the file, and never plays
  /// again: a window read already running lands in an old generation and is dropped.
  func stopForDeletion() {
    halt()
    audio = nil
    state = .unavailable
  }

  /// A small preview of the actual recording. Use the same media source as playback, but
  /// an independent reader so preview seeks never move the player's decode position.
  func waveform() async -> [Float] {
    guard state != .unavailable, durationMs > 0 else { return [] }
    return await Self.readWaveform(media: media, durationMs: durationMs)
  }

  /// #4611: bar heights from RMS levels, on a decibel scale relative to the loudest bar: the
  /// loudest is 1, anything 35 dB or more below it is 0, so speech rises and pauses stay flat.
  nonisolated static func loudness(_ levels: [Float]) -> [Float] {
    let peak = levels.max() ?? 0
    guard peak > 0 else { return levels }
    let floorDecibels: Float = -35
    return levels.map { level in
      let decibels = 20 * log10(max(level / peak, 1e-6))
      return max(0, 1 - decibels / floorDecibels)
    }
  }

  @concurrent
  private static func readWaveform(media: PlaybackMedia, durationMs: Int) async -> [Float] {
    do {
      let source: any PlaybackWindowAudio
      if case .transcript(let audio) = media {
        guard let imported = audio as? ImportedFilePlaybackAudio else { return [] }
        source = imported.independentReader()
      } else {
        source = try open(media)
      }
      // #4611: the voice's shape. A short recording (a dictation) is read whole, so each bar
      // is the loudness of its whole slice; a long one (a meeting) reads six short windows
      // spread at least 2.5 s apart across each slice, so drawing stays quick. Loudness is shown on a decibel
      // scale, the way ears hear it, so speech rises and pauses stay flat.
      let readsWhole = durationMs <= 180_000
      // A long recording's slices are at least 2.5 s wide too, so sampled windows never sit
      // closer than an imported reader's 2 s read-through gap (Codex r2 on #4611).
      let count = min(120, max(1, durationMs / (readsWhole ? 20 : 2_500)))
      var levels: [Float] = []
      levels.reserveCapacity(count)
      for index in 0..<count {
        try Task.checkCancellation()
        let lower = durationMs * index / count
        let upper = durationMs * (index + 1) / count
        var power: Float = 0
        var samplesRead = 0
        if readsWhole {
          let samples = try source.window(startMs: lower, count: max(1, upper - lower))
          power = samples.reduce(Float(0)) { $0 + $1 * $1 }
          samplesRead = samples.count
        } else {
          // Windows at least 2.5 s apart: an imported file's reader decodes straight through
          // gaps under 2 s, which would read the whole file (Codex r1 on #4611).
          let windows = max(1, min(6, (upper - lower) / 2_500))
          let span = max(1, (upper - lower) / windows)
          for part in 0..<windows {
            let samples = try source.window(startMs: lower + part * span, count: min(60, span))
            power += samples.reduce(Float(0)) { $0 + $1 * $1 }
            samplesRead += samples.count
          }
        }
        levels.append((power / Float(max(1, samplesRead))).squareRoot())
      }
      return loudness(levels)
    } catch {
      return []
    }
  }

  // MARK: - Windows

  /// Ends the current generation. A read already running is left to finish (`reading` stays
  /// set), so no more than one read is ever in flight; when it lands it is dropped and the
  /// next read starts from wherever playback is now, however many seeks came in between.
  private func halt() {
    generation += 1
    ranges = nil
    waitingForFlush = false
    ownsPreparedOutput = false
    let receipt = activeReceipt
    activeReceipt = nil
    deinitReceipt.withLock { $0 = (nil, false) }
    output.stop(arbiter?.willStop(self, receipt: receipt) ?? { @MainActor in })
    queued = 0
  }

  /// Reads and queues windows until `windowsAhead` are waiting or the meeting ends.
  private func fill() {
    guard state == .playing, !waitingForFlush, !reading, queued < Self.windowsAhead,
      nextReadMs < durationMs
    else { return }
    reading = true
    let generation = generation
    let startMs = nextReadMs
    let count = min(windowMs, (ranges?[rangeIndex].upperBound ?? durationMs) - startMs)
    let media = media
    let loaded = audio
    let read = read
    Task.detached(priority: .userInitiated) { [weak self] in
      let result: Result<(any PlaybackWindowAudio, [Float]), Error>
      do {
        result = .success(try await read(media, loaded, startMs, count))
      } catch {
        result = .failure(error)
      }
      await self?.queue(result, generation: generation, startMs: startMs, count: count)
    }
  }

  private func queue(
    _ result: Result<(any PlaybackWindowAudio, [Float]), Error>, generation: Int, startMs: Int,
    count: Int
  ) {
    reading = false
    guard generation == self.generation, state == .playing else {
      staleReadsDropped += 1
      fill()
      return
    }
    switch result {
    case .failure:
      becomeUnavailable()
    case .success(let (audio, samples)):
      self.audio = audio
      // Where playback stands once this window has played: its end, or, at the end of a stretch,
      // the start of the next one, so the page never shows the person in between as playing.
      var endMs = startMs + count
      nextReadMs = endMs
      if let ranges, endMs >= ranges[rangeIndex].upperBound {
        if rangeIndex + 1 < ranges.count {
          rangeIndex += 1
          endMs = ranges[rangeIndex].lowerBound
          nextReadMs = endMs
        } else {
          nextReadMs = durationMs  // Nothing is left to read, as at the end of the recording.
        }
      }
      queued += 1
      output.enqueue(samples) { [weak self, endMs] in
        self?.played(generation: generation, endMs: endMs, heardMs: startMs + count)
      }
      fill()
    }
  }

  private func played(generation: Int, endMs: Int, heardMs: Int) {
    guard generation == self.generation, state == .playing else { return }
    queued -= 1
    positionMs = endMs
    if endMs != heardMs { jump = Jump(count: jump.count + 1, refilled: false) }
    if queued == 0, nextReadMs >= durationMs {
      park(at: .finished)
      return
    }
    fill()
  }

  private func becomeUnavailable() {
    halt()
    audio = nil
    state = .unavailable
  }

  // MARK: - Reading (off the main actor)

  enum PlaybackError: Error, Equatable {
    /// Not one listed file could be read: the audio is gone.
    case noReadableAudio
  }

  /// Opens the audio for the first window: the meeting's tracks, or the dictation's file.
  nonisolated static func open(_ media: PlaybackMedia) throws -> any PlaybackWindowAudio {
    switch media {
    case .meeting, .compactedMeeting:
      return MeetingMixedAudio(tracks: try openMeetingTracksReport(media).tracks)
    case .dictation(let url): return try DictationPlaybackAudio(url: url)
    case .transcript(let audio): return audio
    }
  }

  /// A track that skipped a file it could not use (an overlap is not a loss).
  private nonisolated static func hasUnreadableFile(_ track: MeetingTrackAudio) -> Bool {
    track.problems.contains {
      switch $0 {
      case .unreadable, .incompatibleFormat, .empty: return true
      case .overlap: return false
      }
    }
  }

  /// A meeting's readable tracks for `media` (playback and History's Save audio share it, so a
  /// compacted meeting is read through recovery's authority whichever way it is opened), plus
  /// whether recording audio is missing: a recorder file a track could
  /// not read, or (for a compacted meeting) a segment recovery left out as damaged. Save audio
  /// tells the user when the saved file holds silence for such a stretch.
  nonisolated static func openMeetingTracksReport(_ media: PlaybackMedia) throws
    -> (tracks: [MeetingTrackAudio], damaged: Bool)
  {
    switch media {
    case .meeting(let files):
      let tracks = try load(files)
      return (tracks, tracks.contains(where: hasUnreadableFile))
    case .compactedMeeting(let folder, let inventory):
      let report = MeetingTrackRecovery.recover(
        folder: folder, inventory: inventory, identity: MeetingStore.audioFileIdentity(at:))
      let tracks = MeetingTrackKind.allCases.compactMap { kind -> MeetingTrackAudio? in
        let segments = report.segments[kind] ?? []
        guard !segments.isEmpty else { return nil }
        let audio = MeetingTrackAudio(segments: segments, in: folder)
        return audio.isEmpty ? nil : audio
      }
      guard !tracks.isEmpty else { throw PlaybackError.noReadableAudio }
      // `report.problems` are the recording's own files (a segment left out as damaged shows
      // there and nowhere in the tracks); cleaned-copy and compaction notes are not audio loss.
      return (tracks, !report.problems.isEmpty || tracks.contains(where: hasUnreadableFile))
    case .dictation, .transcript: throw PlaybackError.noReadableAudio
    }
  }

  /// Opens the tracks once, on the first window. A damaged file is left out by
  /// `MeetingTrackAudio` and its stretch plays as silence, as the transcript marks it; only a
  /// meeting with no readable file at all is unavailable.
  nonisolated static func load(_ files: TrackSources) throws -> [MeetingTrackAudio] {
    let tracks = MeetingTrackKind.allCases.compactMap { kind -> MeetingTrackAudio? in
      guard let list = files[kind], !list.isEmpty else { return nil }
      return MeetingTrackAudio(sources: list)
    }
    guard tracks.contains(where: { !$0.isEmpty }) else { throw PlaybackError.noReadableAudio }
    return tracks
  }

  /// `count` ms from `startMs`: playback's millisecond view of `mixSamples`.
  nonisolated static func mix(_ tracks: [MeetingTrackAudio], startMs: Int, count: Int) throws
    -> [Float]
  {
    try mixSamples(tracks, start: startMs * samplesPerMs, count: count * samplesPerMs)
  }

  /// `count` samples from timeline sample `start`, every track summed and clipped to the sample
  /// range: the one mix both playback (through `mix`) and History's Save audio (#4799) use, so
  /// a saved file holds what playback plays. A gap is silence; a file the window needs that can
  /// no longer be read (deleted while playing or saving) throws.
  nonisolated static func mixSamples(_ tracks: [MeetingTrackAudio], start: Int, count: Int) throws
    -> [Float]
  {
    var out = [Float](repeating: 0, count: count)
    for track in tracks {
      let part = try track.read(from: start, count: count)
      for i in 0..<count { out[i] += part[i] }
    }
    for i in 0..<count { out[i] = min(1, max(-1, out[i])) }
    return out
  }
}

/// A meeting's tracks, mixed window by window (`MeetingPlaybackController.mix`).
final class MeetingMixedAudio: PlaybackWindowAudio, @unchecked Sendable {
  private let tracks: [MeetingTrackAudio]
  init(tracks: [MeetingTrackAudio]) { self.tracks = tracks }
  func window(startMs: Int, count: Int) throws -> [Float] {
    try MeetingPlaybackController.mix(tracks, startMs: startMs, count: count)
  }
}

/// What one meeting's playback reads: its kept files and its length, from the saved record
/// (#3972 C5). The detail view keeps a player only while this is unchanged, so a recovery that
/// rewrote the inventory, a deletion or a lost file ends or replaces the player.
///
/// #3147 PR4B: with a committed compacted inventory the files are the ones
/// `MeetingAudioSelection` chooses for the recorder's raw segments (asked with the complete
/// logical set, the inventory's cleaned twins included, then filtered to raw: playback is raw),
/// read at the recorder's frame counts. The inventory's id is part of the source, so committing
/// a compacted copy is a different source and rebuilds the player instead of changing files under
/// an unchanged one. An inventory the selector refuses plays the recorder files as listed, whole,
/// never a mix.
struct MeetingPlaybackSource: Hashable, Sendable {
  struct File: Hashable, Sendable {
    let url: URL
    let startMs: Int
    /// The recorder's frame count for a compacted file; nil for a recorder CAF.
    var logicalFrames: Int? = nil
  }

  let files: [MeetingTrackKind: [File]]
  let durationMs: Int
  /// The committed compacted inventory the files come from; nil for the recorder's files.
  let inventoryID: UUID?
  /// #3147 PR4B: the folder and committed inventory a compacted meeting opens through recovery
  /// (`PlaybackMedia.compactedMeeting`); nil for the recorder's files.
  let compacted: Compacted?

  /// A committed inventory and its folder. Equal by the whole inventory; hashed by its id.
  struct Compacted: Hashable, Sendable {
    let folder: URL
    let inventory: MeetingCompressedInventory

    static func == (a: Compacted, b: Compacted) -> Bool {
      a.folder == b.folder && a.inventory == b.inventory
    }

    func hash(into hasher: inout Hasher) {
      hasher.combine(folder)
      hasher.combine(inventory.id)
    }
  }

  init(record: MeetingRecord, folder: URL) {
    durationMs = record.recordedDurationMs
    let recorderFiles = record.segments.mapValues { segments in
      segments.map { File(url: folder.appendingPathComponent($0.fileName), startMs: $0.startMs) }
    }
    guard let inventory = record.compressedAudio else {
      files = recorderFiles
      inventoryID = nil
      compacted = nil
      return
    }
    var logical: [MeetingLogicalSegment] = []
    for track in MeetingTrackKind.allCases {
      for segment in record.segments[track] ?? [] {
        logical.append(MeetingLogicalSegment(track: track, variant: .raw, segment: segment))
      }
    }
    for entry in inventory.segments where entry.variant == .cleaned {
      logical.append(
        MeetingLogicalSegment(track: entry.track, variant: .cleaned, segment: entry.source))
    }
    guard let selected = try? MeetingAudioSelection.select(logical: logical, inventory: inventory)
    else {
      files = recorderFiles
      inventoryID = nil
      compacted = nil
      return
    }
    var chosen: [MeetingTrackKind: [File]] = [:]
    for item in selected where item.key.variant == .raw {
      chosen[item.key.track, default: []].append(
        File(
          url: folder.appendingPathComponent(item.fileName), startMs: item.logical.startMs,
          logicalFrames: item.encoding == .aacM4A ? item.logical.frameCount : nil))
    }
    files = chosen
    inventoryID = inventory.id
    compacted = Compacted(folder: folder, inventory: inventory)
  }

  /// What a player opens: a compacted meeting through recovery, else the listed files.
  var media: PlaybackMedia {
    if let compacted {
      return .compactedMeeting(folder: compacted.folder, inventory: compacted.inventory)
    }
    return .meeting(trackSources)
  }

  /// What a reader opens (`MeetingTrackAudio(sources:)`).
  var trackSources: MeetingPlaybackController.TrackSources {
    files.mapValues {
      $0.map { MeetingTrackAudio.SourceFile(url: $0.url, startMs: $0.startMs, logicalFrames: $0.logicalFrames) }
    }
  }

  /// What the detail view does with its player when the source changes.
  enum Change: Equatable {
    case keep
    case replace
    case drop
  }

  static func change(from current: MeetingPlaybackSource?, to new: MeetingPlaybackSource?) -> Change {
    guard let new else { return .drop }
    return current == new ? .keep : .replace
  }
}
