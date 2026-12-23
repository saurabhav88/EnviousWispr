import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #5613. When this fails, pressing play beside a name on Done plays somebody else too, plays
/// that person's words out of order or twice, or guesses at words whose place is not known.
@Suite("One speaker's stretches of a file (#5613)", .tags(.productOutcome))
struct SpeakerPlaylistTests {
  private static func turn(_ speaker: String, _ start: Int?, _ end: Int?) -> Turn {
    Turn(
      id: UUID().uuidString, speakerId: speaker, startMs: start, endMs: end,
      originalTextRange: 0..<1)
  }

  @Test("in the order they are heard; a silence is played through, another person never")
  func orderAndMerging() {
    let turns = [
      Self.turn("s1", 0, 900), Self.turn("s1", 1_200, 2_000), Self.turn("s2", 2_000, 3_000),
      // Saved out of order.
      Self.turn("s1", 7_000, 8_000), Self.turn("s1", 3_000, 4_000),
      Self.turn("unknown", 5_000, 6_000),
    ]
    #expect(
      SpeakerPlaylist.ranges(turns: turns, speakerID: "s1")
        == [0..<2_000, 3_000..<4_000, 7_000..<8_000])
    #expect(SpeakerPlaylist.ranges(turns: turns, speakerID: "s2") == [2_000..<3_000])
    #expect(SpeakerPlaylist.ranges(turns: turns, speakerID: "nobody").isEmpty)
  }

  @Test("a turn without a usable start and end is left out")
  func untimedTurns() {
    let turns = [
      Self.turn("s1", nil, 500), Self.turn("s1", 600, nil), Self.turn("s1", 700, 700),
      Self.turn("s1", 900, 800), Self.turn("s1", 1_000, 1_100),
      // Another speaker's turn with no times cannot be known to stand between, so it splits nothing.
      Self.turn("s2", nil, nil), Self.turn("s1", 1_200, 1_300),
    ]
    #expect(SpeakerPlaylist.ranges(turns: turns, speakerID: "s1") == [1_000..<1_300])
  }

  @Test("everyone named is listed in order; only a person with something to play can be played")
  func listedSpeakers() {
    let turns = [
      Self.turn("s2", 0, 900), Self.turn("unknown", 900, 1_000), Self.turn("s1", 1_000, 1_000),
      Self.turn("s2", 1_200, 1_300),
    ]
    let listed = TranscribeFileSpeaker.all(turns: turns, names: ["s2": "Ada", "s1": "Speaker 2"])
    #expect(listed.map(\.name) == ["Ada", "Speaker 2"])
    for speaker in listed {
      #expect(
        speaker.isTimed == !SpeakerPlaylist.ranges(turns: turns, speakerID: speaker.id).isEmpty)
    }
    #expect(listed.map(\.isTimed) == [true, false])
    #expect(TranscribeFileSpeaker.all(turns: nil, names: [:]).isEmpty)
  }

  @Test("two people talking over each other: the shared part plays once")
  func overlaps() {
    let turns = [
      Self.turn("s1", 0, 2_000), Self.turn("s2", 500, 900), Self.turn("s1", 1_500, 2_500),
      Self.turn("s2", 2_100, 2_200), Self.turn("s1", 2_300, 2_400),
    ]
    #expect(
      SpeakerPlaylist.ranges(turns: turns, speakerID: "s1") == [0..<2_000, 2_000..<2_500])
  }
}
