import AVFoundation
import Accelerate

/// What a chosen file looks like before anything runs (#5613): its sound as bars and, for a
/// video, one picture. Held in memory only and never written anywhere.
struct FilePreview: @unchecked Sendable {
  static let barCount = 120

  /// 0...1 per bar, on the loudness scale History's player draws.
  let levels: [Float]
  /// Nil for a sound file, and when the picture could not be read in time. `CGImage` is
  /// immutable, which is what makes this value safe to hand between threads.
  let still: CGImage?

  /// The file's loudness in `barCount` equal slices.
  @concurrent
  nonisolated static func levels(of samples: [Float]) async -> [Float] {
    guard !samples.isEmpty else { return [] }
    let count = min(barCount, samples.count)
    let bars = samples.withUnsafeBufferPointer { all in
      (0..<count).map { index -> Float in
        let lower = all.count * index / count
        let upper = all.count * (index + 1) / count
        return vDSP.rootMeanSquare(UnsafeBufferPointer(rebasing: all[lower..<upper]))
      }
    }
    return MeetingPlaybackController.loudness(bars)
  }

  /// One picture from early in a video. Nil for a sound file, an unreadable video, or a read
  /// that takes longer than `stillTimeLimit` in all: a picture is never worth a wait.
  @concurrent
  nonisolated static func still(of url: URL) async -> CGImage? {
    let lookup = Task { await readStill(of: url) }
    let limit = Task {
      try? await Task.sleep(for: stillTimeLimit)
      if !Task.isCancelled { lookup.cancel() }
    }
    defer { limit.cancel() }
    return await withTaskCancellationHandler {
      await lookup.value
    } onCancel: {
      lookup.cancel()
    }
  }

  @concurrent
  nonisolated private static func readStill(of url: URL) async -> CGImage? {
    let asset = AVURLAsset(url: url)
    // Shared with cancellation, which only ever calls its cancel, a call that may come from any
    // thread while a picture is being made.
    nonisolated(unsafe) let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: 640, height: 360)
    return await withTaskCancellationHandler {
      guard let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty,
        let length = try? await asset.load(.duration), length.isNumeric, !Task.isCancelled
      else { return nil }
      let moment = CMTime(seconds: min(30, length.seconds / 10), preferredTimescale: 600)
      return try? await generator.image(at: moment).image
    } onCancel: {
      asset.cancelLoading()
      generator.cancelAllCGImageGeneration()
    }
  }

  nonisolated static let stillTimeLimit: Duration = .seconds(3)
}
