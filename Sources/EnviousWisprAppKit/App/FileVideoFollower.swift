@preconcurrency import AVFoundation
import Foundation
import Observation

/// The one picture track of a file that can be shown beside its sound (#5634).
struct FileVideo: Equatable, Sendable {
  let trackID: CMPersistentTrackID
}

enum FileVideoTrack {
  /// The picture of `asset`, or nil for a file that has only sound or whose picture this Mac
  /// cannot show. The first track that is switched on decides. One frame is no video: a sound
  /// file can carry its cover that way.
  @concurrent
  nonisolated static func usable(in asset: AVURLAsset) async -> FileVideo? {
    guard let tracks = try? await asset.loadTracks(withMediaType: .video) else { return nil }
    for track in tracks {
      guard let isEnabled = try? await track.load(.isEnabled) else { return nil }
      guard isEnabled else { continue }
      guard
        let (plays, decodes, size, frameRate, range) = try? await track.load(
          .isPlayable, .isDecodable, .naturalSize, .nominalFrameRate, .timeRange),
        plays, decodes, size.width > 0, size.height > 0, frameRate > 0,
        // The number of frames, with room for a length that is not a whole number of them.
        range.duration.seconds * Double(frameRate) > 1.5
      else { return nil }
      return FileVideo(trackID: track.trackID)
    }
    return nil
  }
}

/// The silent picture of one file, kept at the place of one sound player (#5634).
///
/// The sound player stays the only owner of time, speed and jumps. This only reads it, so a fault
/// of the picture never reaches the sound. `FileVideoSync` decides where the picture has to be;
/// this holds the video, reads the host clock and does what was decided.
@MainActor
@Observable
final class FileVideoFollower {
  enum Status: Equatable {
    /// Nothing is known yet, or the first frame is still on its way.
    case checking
    /// `layer` has a frame to show.
    case showing
    /// No picture: a sound file, one that cannot be shown, or the file was let go.
    case none
  }

  private(set) var status: Status = .checking
  let sound: MeetingPlaybackController
  /// Shows the picture wherever it is mounted. It is mounted before it has a first frame.
  let layer = AVPlayerLayer()
  let picture = AVPlayer()

  /// Whether anyone can see the picture. It stands still while nobody can.
  @ObservationIgnored var isOnScreen: Bool {
    didSet { follow(sync.shown(isOnScreen, at: Self.hostTime())) }
  }

  @ObservationIgnored private var sync: FileVideoSync
  @ObservationIgnored private(set) var check: Task<Void, Never>?
  @ObservationIgnored private var silence: Task<Void, Never>?
  @ObservationIgnored private var observations: [NSKeyValueObservation] = []
  @ObservationIgnored private var isDropped = false
  /// The video is open and its sound is off, so it may be moved and run.
  @ObservationIgnored private var isReady = false
  /// Where the picture stands, or will when its seek ends; nil while it runs.
  @ObservationIgnored private var placeMs: Int?
  /// Counts the seeks, so the end of one that a newer one replaced says nothing.
  @ObservationIgnored private var seeks = 0
  @ObservationIgnored private var isSeeking = false

  init(
    sound: MeetingPlaybackController, url: URL, isOnScreen: Bool = true,
    findVideo: @escaping @Sendable (AVURLAsset) async -> FileVideo? = FileVideoTrack.usable(in:)
  ) {
    self.sound = sound
    self.isOnScreen = isOnScreen
    sync = FileVideoSync(isShown: isOnScreen)
    picture.isMuted = true
    // `setRate(_:time:atHostTime:)` raises an exception while this is on.
    picture.automaticallyWaitsToMinimizeStalling = false
    picture.allowsExternalPlayback = false
    picture.actionAtItemEnd = .pause
    picture.preventsDisplaySleepDuringVideoPlayback = false
    // The clock its times are given in. Apple names this use: a picture whose sound is played by
    // other means.
    picture.sourceClock = CMClockGetHostTimeClock()
    layer.videoGravity = .resizeAspect
    // From the start, so the clock is known when the video opens while the sound plays.
    _ = sync.heard(watchSound(), at: Self.hostTime())
    check = Task { [weak self] in
      let asset = AVURLAsset(url: url)
      let video = await findVideo(asset)
      self?.open(video, of: asset)
    }
  }

  /// Lets go of the file. Nothing after this changes anything.
  func drop() {
    isDropped = true
    isReady = false
    check?.cancel()
    stopRunning()
    for observation in observations { observation.invalidate() }
    observations = []
    picture.replaceCurrentItem(with: nil)
    layer.player = nil
    status = .none
  }

  // MARK: - The video

  private func open(_ video: FileVideo?, of asset: AVURLAsset) {
    guard !isDropped else { return }
    guard let video else { return drop() }
    let item = AVPlayerItem(asset: asset)
    observations = [
      item.observe(\.status, options: .initial) { [weak self] item, _ in
        let status = item.status
        Task { @MainActor in self?.itemBecame(status, video) }
      },
      layer.observe(\.isReadyForDisplay) { [weak self] _, _ in
        Task { @MainActor in self?.showOnceReady() }
      },
    ]
    layer.player = picture
    picture.replaceCurrentItem(with: item)
  }

  private func itemBecame(_ itemStatus: AVPlayerItem.Status, _ video: FileVideo) {
    guard !isDropped else { return }
    switch itemStatus {
    case .readyToPlay:
      guard !isReady, let item = picture.currentItem else { return }
      // Before anything runs: the sound is the sound player's, and one picture is enough.
      for track in item.tracks {
        guard let source = track.assetTrack else { continue }
        if source.mediaType == .audio
          || (source.mediaType == .video && source.trackID != video.trackID)
        {
          track.isEnabled = false
        }
      }
      isReady = true
      follow(sync.wanted(at: Self.hostTime()), jumped: true)
    case .failed:
      drop()
    case .unknown:
      break
    @unknown default:
      break
    }
  }

  /// A frame from before the first seek ended would show another moment.
  private func showOnceReady() {
    guard status == .checking, isReady, !isSeeking, layer.isReadyForDisplay else { return }
    status = .showing
  }

  // MARK: - The sound

  /// Reads the sound player and asks to be told of its next change.
  private func watchSound() -> FileVideoSync.Reading {
    withObservationTracking {
      FileVideoSync.Reading(
        ms: sound.positionMs, jump: sound.jump, state: sound.state, rate: sound.playbackRate)
    } onChange: { [weak self] in
      // Runs inside the write itself, before the new value can be read: this is the moment. The
      // values are read on the next turn, when all of them are written. After a busy moment that
      // can be the place of a second window. This moment is not too early for it: its turn was
      // already waiting, so it had been heard.
      let host = Self.hostTime()
      Task { @MainActor in self?.soundChanged(at: host) }
    }
  }

  private func soundChanged(at host: UInt64) {
    guard !isDropped else { return }
    let jump = sync.last?.jump
    let reading = watchSound()
    guard reading.state != .unavailable else { return drop() }
    let step = sync.heard(reading, at: host)
    if step == .none {
      checkPicture()
    } else {
      follow(step, jumped: reading.jump != jump)
    }
  }

  /// At each tick, so at most eight times a second, and never while the picture stands.
  private func checkPicture() {
    guard isReady, !isSeeking, placeMs == nil else { return }
    let host = Self.hostTime()
    let shown = picture.currentTime()
    guard shown.isNumeric else { return }
    follow(sync.pictureIs(at: Int((shown.seconds * 1_000).rounded()), host: host))
  }

  /// Wakes when the sound would count as silent, about once a second while the picture runs.
  private func watchForSilence() {
    guard silence == nil else { return }
    silence = Task { [weak self] in
      while !Task.isCancelled, let wait = self?.untilSilent() {
        guard (try? await Task.sleep(for: wait)) != nil else { return }
      }
    }
  }

  private func untilSilent() -> Duration? {
    let host = Self.hostTime()
    follow(sync.silent(at: host))
    guard let from = sync.silentFrom else {
      silence = nil
      return nil
    }
    return .nanoseconds(max(1_000_000, Int64(from) - Int64(host)))
  }

  // MARK: - The picture

  /// `jumped`: the place changed, so the picture is sought exactly before it runs on.
  private func follow(_ step: FileVideoSync.Step, jumped: Bool = false) {
    guard isReady else { return }
    switch step {
    case .none:
      break
    case .hold(let ms):
      stopRunning()
      if placeMs != ms { seek(toMs: ms) }
    case .run(let ms, let host, let rate):
      picture.preventsDisplaySleepDuringVideoPlayback = true
      watchForSilence()
      if jumped {
        seek(toMs: ms)
      } else if isSeeking {
        break  // `sought` runs it, from where the ear is by then.
      } else if let placeMs, placeMs != ms {
        seek(toMs: ms)
      } else {
        run(ms, at: host, rate: rate)
      }
    }
  }

  private func stopRunning() {
    silence?.cancel()
    silence = nil
    picture.pause()
    picture.preventsDisplaySleepDuringVideoPlayback = false
  }

  /// Apple's promise: the picture's time "will be (or was)" this place when the host clock is (or
  /// was) at this time, so a time that has passed is right too. No seek is needed for that.
  private func run(_ ms: Int, at host: UInt64, rate: Float) {
    placeMs = nil
    picture.setRate(
      rate, time: Self.time(ms),
      atHostTime: CMTime(value: CMTimeValue(host), timescale: 1_000_000_000))
  }

  private func seek(toMs ms: Int) {
    placeMs = ms
    isSeeking = true
    seeks += 1
    let asked = seeks
    picture.seek(to: Self.time(ms), toleranceBefore: .zero, toleranceAfter: .zero) {
      [weak self] _ in
      Task { @MainActor in self?.sought(asked) }
    }
  }

  private func sought(_ asked: Int) {
    guard isReady, asked == seeks else { return }
    isSeeking = false
    if case .run(let ms, let host, let rate) = sync.wanted(at: Self.hostTime()) {
      run(ms, at: host, rate: rate)
    }
    showOnceReady()
  }

  private static func time(_ ms: Int) -> CMTime {
    CMTime(value: CMTimeValue(ms), timescale: 1_000)
  }

  /// Nanoseconds of the host clock, the one `picture` runs on.
  private nonisolated static func hostTime() -> UInt64 {
    let now = CMClockGetTime(CMClockGetHostTimeClock())
    return UInt64(
      CMTimeConvertScale(now, timescale: 1_000_000_000, method: .roundHalfAwayFromZero).value)
  }
}
