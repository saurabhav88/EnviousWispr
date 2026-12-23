/// The chosen file's decoded sound as a player reads it (#5613), so Set up can play a file
/// that has no History row, a Share copy included. Shares the samples; it never copies the
/// whole recording.
final class DecodedSamplesPlaybackAudio: PlaybackWindowAudio {
  private let samples: [Float]

  init(samples: [Float]) { self.samples = samples }

  var durationMs: Int { samples.count / MeetingPlaybackController.samplesPerMs }

  func window(startMs: Int, count: Int) throws -> [Float] {
    let perMs = MeetingPlaybackController.samplesPerMs
    let wanted = max(0, count) * perMs
    let lower = min(max(0, startMs) * perMs, samples.count)
    let upper = min(lower + wanted, samples.count)
    return Array(samples[lower..<upper])
      + repeatElement(0, count: wanted - (upper - lower))
  }
}
