import EnviousWisprCore

/// The stretches of a recording one speaker talks in, for "Who is talking" on the Done step of
/// Transcribe a File (#5613). `MeetingPlaybackController.play(only:)` plays them.
enum SpeakerPlaylist {
  /// `speakerID`'s stretches in milliseconds, in the order they are heard.
  ///
  /// A turn with no saved start and end, or with an end that is not after its start, is left out:
  /// playing it would be a guess. Two stretches become one only when no other speaker's timed
  /// turn starts between them, so a short silence plays on and another person's turn does not. A
  /// file's turns are cut from words in the order they are heard, so one turn never holds
  /// another; where two people talk at once, both are heard. Where two turns of this speaker
  /// overlap, the shared part plays once.
  static func ranges(turns: [Turn], speakerID: String) -> [Range<Int>] {
    let timed = turns.compactMap { turn -> (speaker: String, range: Range<Int>)? in
      guard let start = turn.startMs, let end = turn.endMs, end > start else { return nil }
      return (turn.speakerId, start..<end)
    }
    var ranges: [Range<Int>] = []
    var continues = false
    for (speaker, range) in timed.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
      guard speaker == speakerID else {
        continues = false
        continue
      }
      if continues, let last = ranges.last {
        ranges[ranges.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
      } else {
        let start = max(range.lowerBound, ranges.last?.upperBound ?? 0)
        if start < range.upperBound { ranges.append(start..<range.upperBound) }
      }
      continues = true
    }
    return ranges
  }
}
