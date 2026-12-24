import Testing

@testable import EnviousWisprAppKit

/// #5634: the rules that keep a silent picture at the place of the sound. When these fail, the
/// lips and the words do not match, or the picture runs on without the sound. Host times are
/// invented; no video, no clock.
@Suite("A silent picture follows the sound (#5634)", .tags(.productOutcome))
struct FileVideoSyncTests {
  private typealias Step = FileVideoSync.Step

  /// A sound player and its host times, in milliseconds from an invented start.
  private struct Sound {
    var sync = FileVideoSync()
    var now = FileVideoSync.Reading(
      ms: 0, jump: .init(count: 0, refilled: false), state: .paused, rate: 1)

    init(at ms: Int = 0) {
      now.ms = ms
      _ = sync.heard(now, at: FileVideoSyncTests.host(0))
    }

    mutating func turns(_ state: MeetingPlaybackController.State, at host: Int) -> Step {
      now.state = state
      return sync.heard(now, at: FileVideoSyncTests.host(host))
    }
    mutating func hears(_ ms: Int, at host: Int) -> Step {
      now.ms = ms
      return sync.heard(now, at: FileVideoSyncTests.host(host))
    }
    mutating func jumps(to ms: Int, at host: Int, refilled: Bool = true) -> Step {
      now.jump = .init(count: now.jump.count + 1, refilled: refilled)
      return hears(ms, at: host)
    }
    mutating func pictureIs(at ms: Int, _ host: Int) -> Step {
      sync.pictureIs(at: ms, host: FileVideoSyncTests.host(host))
    }
  }

  private static func host(_ ms: Int) -> UInt64 { 7_000_000_000_000 + UInt64(ms) * 1_000_000 }

  private func run(_ ms: Int, at host: Int, rate: Float = 1) -> Step {
    .run(ms: ms, at: Self.host(host), rate: rate)
  }

  /// Plays from 0 at host 1000, heard after 50 ms and compared once: the ear is at `host - 1050`.
  private func playing() -> Sound {
    var sound = Sound()
    _ = sound.turns(.playing, at: 1_000)
    _ = sound.hears(250, at: 1_300)
    _ = sound.pictureIs(at: 250, 1_300)
    return sound
  }

  @Test("a start runs at once; the first tick corrects it and teaches the output's delay")
  func start() {
    var sound = Sound(at: 5_000)
    #expect(sound.turns(.starting, at: 900) == .none, "it stands there already")
    #expect(sound.turns(.playing, at: 1_000) == run(5_000, at: 1_050))
    // Heard after 80 ms, not 50.
    #expect(sound.hears(5_250, at: 1_330) == .none)
    #expect(sound.pictureIs(at: 5_280, 1_330) == run(5_250, at: 1_330))
    #expect(sound.pictureIs(at: 5_280, 1_330) == .none, "only the first check is that strict")
    _ = sound.turns(.paused, at: 1_400)
    #expect(sound.turns(.playing, at: 2_000) == run(5_250, at: 2_080))
  }

  @Test("a start is expected after the middle one of the last five delays")
  func learnedDelay() {
    var sound = Sound()
    // How late each start is heard, one of them far out, and what the starts before it taught.
    let starts = [(60, 50), (300, 60), (40, 60), (100, 60), (110, 60), (90, 100), (80, 100)]
    for (index, (delay, learned)) in starts.enumerated() {
      let place = index * 250
      let host = 1_000 + index * 1_000
      #expect(sound.turns(.playing, at: host) == run(place, at: host + learned), "start \(index)")
      _ = sound.hears(place + 250, at: host + delay + 250)
      _ = sound.turns(.paused, at: host + 900)
    }
  }

  @Test("steady ticks change nothing; more than 40 ms off is corrected")
  func steady() {
    var sound = playing()
    for tick in 2...20 {
      let host = 1_050 + tick * 250 + [0, 12, 3][tick % 3]
      #expect(sound.hears(tick * 250, at: host) == .none)
      #expect(sound.pictureIs(at: host - 1_050, host) == .none)
    }
    #expect(sound.pictureIs(at: 5_040, 6_050) == .none)
    #expect(sound.pictureIs(at: 5_060, 6_050) == run(5_000, at: 6_050))
    #expect(sound.pictureIs(at: 4_940, 6_050) == run(5_000, at: 6_050))
  }

  @Test("a tick that comes late does not move the clock")
  func lateTick() {
    var sound = playing()
    #expect(sound.hears(500, at: 1_750) == .none)
    #expect(sound.pictureIs(at: 700, 1_750) == .none)
  }

  @Test("after eight ticks that all come later, the clock follows them")
  func oldTick() {
    var sound = playing()
    for tick in 2...8 { _ = sound.hears(tick * 250, at: 1_080 + tick * 250) }
    #expect(sound.sync.wanted(at: Self.host(3_100)) == run(2_050, at: 3_100), "seven are too few")
    _ = sound.hears(2_250, at: 3_330)
    #expect(sound.sync.wanted(at: Self.host(3_350)) == run(2_270, at: 3_350))
  }

  @Test("a jump is a jump however small; the last of two wins")
  func jumps() {
    var sound = playing()
    #expect(sound.hears(500, at: 1_550) == .none)
    #expect(sound.jumps(to: 600, at: 1_600) == run(600, at: 1_650))
    #expect(sound.jumps(to: 30_000, at: 1_610) == run(30_000, at: 1_660))
    // The seek for it ended late: the picture joins where the ear is by then.
    #expect(sound.sync.wanted(at: Self.host(1_900)) == run(30_240, at: 1_900))
    _ = sound.hears(30_250, at: 1_910)
    #expect(sound.pictureIs(at: 30_275, 1_910) == run(30_250, at: 1_910))
  }

  @Test("the next stretch of a speaker is heard at once, also after one shorter than a window")
  func stretches() {
    var sound = playing()
    #expect(sound.jumps(to: 9_000, at: 1_550, refilled: false) == run(9_000, at: 1_550))
    _ = sound.hears(9_250, at: 1_800)
    #expect(sound.pictureIs(at: 9_250, 1_800) == .none)

    var short = Sound(at: 1_000)
    _ = short.turns(.playing, at: 1_000)
    #expect(short.jumps(to: 2_000, at: 1_190, refilled: false) == run(2_000, at: 1_190))
    #expect(short.jumps(to: 3_000, at: 1_290, refilled: false) == run(3_000, at: 1_290))
    // How long those stretches were is not known, so they teach nothing about the delay.
    #expect(short.jumps(to: 8_000, at: 1_300) == run(8_000, at: 1_350))
  }

  @Test("a new speed goes on from where the ear is")
  func speed() {
    var sound = playing()
    sound.now.rate = 2
    #expect(sound.hears(250, at: 1_400) == run(350, at: 1_400, rate: 2))
    #expect(sound.hears(500, at: 1_475) == .none)
    #expect(sound.pictureIs(at: 500, 1_475) == .none)
    #expect(sound.pictureIs(at: 560, 1_475) == run(500, at: 1_475, rate: 2))

    // Changed before the start is heard: still due at the same moment.
    var early = Sound(at: 4_000)
    _ = early.turns(.playing, at: 1_000)
    early.now.rate = 2
    #expect(early.hears(4_000, at: 1_020) == run(4_000, at: 1_050, rate: 2))
  }

  @Test("without sound the picture stands, with one seek for each place")
  func stands() {
    var sound = playing()
    #expect(sound.turns(.paused, at: 1_400) == .hold(ms: 250))
    #expect(sound.turns(.starting, at: 1_500) == .none)
    #expect(sound.jumps(to: 8_000, at: 1_600) == .hold(ms: 8_000))
    #expect(sound.sync.wanted(at: Self.host(1_700)) == .hold(ms: 8_000))
    _ = sound.turns(.playing, at: 2_000)
    sound.now.state = .finished
    #expect(sound.hears(9_000, at: 3_000) == .hold(ms: 9_000))
  }

  @Test("one second without a tick holds the picture; the next tick runs it")
  func silence() {
    var sound = playing()
    #expect(sound.sync.silentFrom == Self.host(2_300))
    #expect(sound.sync.silent(at: Self.host(2_299)) == .none)
    #expect(sound.sync.silent(at: Self.host(2_300)) == .hold(ms: 250))
    #expect(sound.sync.silentFrom == nil)
    #expect(sound.pictureIs(at: 250, 2_400) == .none)
    #expect(sound.hears(500, at: 2_900) == run(500, at: 2_900))
  }

  @Test("a covered window holds the picture; on return it is where the ear is")
  func covered() {
    var sound = playing()
    #expect(sound.sync.shown(false, at: Self.host(1_400)) == .hold(ms: 250))
    #expect(sound.hears(500, at: 1_550) == .none)
    #expect(sound.jumps(to: 7_000, at: 1_600, refilled: false) == .none)
    #expect(sound.sync.shown(true, at: Self.host(1_700)) == run(7_100, at: 1_700))

    // Covered while the sound stopped without a word: it stays where the sound was last.
    #expect(sound.sync.shown(false, at: Self.host(1_800)) == .hold(ms: 7_000))
    _ = sound.hears(7_250, at: 1_850)
    #expect(sound.sync.shown(true, at: Self.host(9_000)) == .hold(ms: 7_250))
  }
}
