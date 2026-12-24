/// Where a silent picture has to be so that it shows what the ear hears (#5634). It decides from
/// what the sound player publishes and when, and knows nothing of the video itself.
///
/// Every host time is in nanoseconds of the Mac's host clock. The owner reads the clock and hands
/// the time in, so nothing here waits and a test invents its own times.
///
/// A tick is a new position with the same jump: the end of the window that was just heard, so at
/// the tick's host time the ear is at that position. A busy main actor makes a tick late, never
/// early. Host time minus position (divided by the speed) is therefore the moment at which the
/// start of the recording would have been heard, plus how late the tick was, and the smallest of
/// the last few is the clock.
struct FileVideoSync {
  /// What the sound player says at one moment.
  struct Reading: Equatable {
    var ms: Int
    var jump: MeetingPlaybackController.Jump
    var state: MeetingPlaybackController.State
    var rate: Float
  }

  enum Step: Equatable {
    /// The picture is right as it is.
    case none
    /// Stand still at this place.
    case hold(ms: Int)
    /// Run so that `ms` shows at host time `at`, which may have passed or be still to come.
    case run(ms: Int, at: UInt64, rate: Float)
  }

  /// How far the picture may be off, in milliseconds, before it is corrected.
  static let limitMs = 40.0
  /// The same at the first tick after a start, a jump or a new speed, whose clock was a guess.
  static let firstLimitMs = 20.0
  /// Without a tick for this long the sound is not running, whatever its state says.
  static let silence: UInt64 = 1_000_000_000
  /// How long after a start the sound comes out, until this output has shown its own delay.
  static let firstStartDelay: Int64 = 50_000_000
  static let keptTicks = 8
  static let keptDelays = 5

  private(set) var last: Reading?
  private var isShown: Bool
  private var isSilent = false
  /// Where the picture was last told to stand; nil while it runs.
  private var heldMs: Int?

  private var rate: Float = 1
  /// Where the last start or jump began. The ear is never before it.
  private var placeMs = 0
  /// The clock as expected, until the first tick.
  private var expected: Int64 = 0
  /// The clock as each of the last ticks tells it.
  private var ticks: [Int64] = []
  /// When the start or jump happened whose first window has not been heard yet.
  private var changedAt: UInt64?
  /// How long the last starts and jumps took until they were heard.
  private var delays: [Int64] = []
  /// No tick has been compared with the picture since the clock was a guess.
  private var isFirstCheck = false
  private var lastSignAt: UInt64 = 0

  init(isShown: Bool = true) {
    self.isShown = isShown
  }

  /// When the sound counts as silent unless a tick comes first; nil while the picture stands.
  var silentFrom: UInt64? { runs ? lastSignAt + Self.silence : nil }

  private var runs: Bool { last?.state == .playing && isShown && !isSilent }

  // MARK: - What happened

  /// The sound player changed: `reading` is what it says now, `host` when it changed.
  mutating func heard(_ reading: Reading, at host: UInt64) -> Step {
    let before = last
    last = reading
    switch reading.state {
    case .idle, .starting, .paused, .finished, .unavailable:
      ticks = []
      changedAt = nil
      isSilent = false
      return stand()
    case .playing:
      break
    }
    guard let before, before.state == .playing else { return start(reading, at: host) }
    if reading.jump != before.jump {
      if reading.jump.refilled { return start(reading, at: host) }
      // The next stretch was queued behind the last one, so it is being heard now.
      begin(reading, at: host)
      ticks = [clock(ms: Double(reading.ms), host: host)]
      return run(at: host)
    }
    if reading.rate != rate {
      let ear = reading.ms > before.ms ? (ms: Double(reading.ms), host: host) : ear(at: host)
      rate = reading.rate
      ticks = []
      changedAt = nil
      expected = clock(ms: ear.ms, host: ear.host)
      isFirstCheck = true
      return run(at: host)
    }
    guard reading.ms > before.ms else { return .none }
    return tick(ms: reading.ms, at: host)
  }

  /// The picture shows `ms` at `host`: whether that is near enough to the ear.
  mutating func pictureIs(at ms: Int, host: UInt64) -> Step {
    guard runs, !ticks.isEmpty else { return .none }
    let limit = isFirstCheck ? Self.firstLimitMs : Self.limitMs
    isFirstCheck = false
    guard abs(Double(ms) - ear(at: host).ms) > limit else { return .none }
    return run(at: host)
  }

  /// Holds the picture once no tick has come for `silence`. The next tick runs it again.
  mutating func silent(at host: UInt64) -> Step {
    guard let silentFrom, host >= silentFrom else { return .none }
    return fallSilent()
  }

  /// The window was covered or hidden, or can be seen again. The ticks are followed all the
  /// time, so on return the ear's place is known at once.
  mutating func shown(_ isShown: Bool, at host: UInt64) -> Step {
    guard isShown != self.isShown else { return .none }
    self.isShown = isShown
    guard last?.state == .playing else { return .none }
    guard isShown else { return stand() }
    guard host < lastSignAt + Self.silence else { return fallSilent() }
    isFirstCheck = true
    return run(at: host)
  }

  /// What the picture has to do now, for one that was busy (a seek, a file being opened) while
  /// the steps went by. It aims at where the ear is at `host`, not where it was then.
  func wanted(at host: UInt64) -> Step {
    if runs {
      let ear = ear(at: host)
      return .run(ms: Int(ear.ms.rounded()), at: ear.host, rate: rate)
    }
    guard let ms = heldMs ?? last?.ms else { return .none }
    return .hold(ms: ms)
  }

  // MARK: - The clock

  /// The host time at which 0 ms would have been heard, from one place and its time.
  private func clock(ms: Double, host: UInt64) -> Int64 {
    Int64(host) - Int64((ms * 1_000_000 / Double(rate)).rounded())
  }

  /// Where the ear is at `host`; before a start is heard, the start's place and when it is due.
  private func ear(at host: UInt64) -> (ms: Double, host: UInt64) {
    let clock = ticks.min() ?? expected
    let ms = Double(Int64(host) - clock) * Double(rate) / 1_000_000
    guard ms < Double(placeMs) else { return (ms, host) }
    let due = clock + Int64((Double(placeMs) * 1_000_000 / Double(rate)).rounded())
    return (Double(placeMs), UInt64(max(due, Int64(host))))
  }

  /// The middle of the last few, the smaller one of two: a tick can only make a delay too long.
  private var startDelay: Int64 {
    delays.isEmpty ? Self.firstStartDelay : delays.sorted()[(delays.count - 1) / 2]
  }

  // MARK: - Steps

  private mutating func begin(_ reading: Reading, at host: UInt64) {
    isSilent = false
    placeMs = reading.ms
    rate = reading.rate
    ticks = []
    changedAt = nil
    isFirstCheck = true
    lastSignAt = host
  }

  /// Play, or a seek while playing: the sound is read again and comes out a little later.
  private mutating func start(_ reading: Reading, at host: UInt64) -> Step {
    begin(reading, at: host)
    changedAt = host
    expected = clock(ms: Double(reading.ms), host: host) + startDelay
    return run(at: host)
  }

  private mutating func tick(ms: Int, at host: UInt64) -> Step {
    if let changedAt {
      self.changedAt = nil
      let window = Int64((Double(ms - placeMs) * 1_000_000 / Double(rate)).rounded())
      let delay = Int64(host) - Int64(changedAt) - window
      // Longer than that is a disk or a device waking up, not this output's own delay.
      if delay < Int64(Self.silence) {
        delays = Array((delays + [max(0, delay)]).suffix(Self.keptDelays))
      }
    }
    ticks = Array((ticks + [clock(ms: Double(ms), host: host)]).suffix(Self.keptTicks))
    lastSignAt = host
    guard isSilent else { return .none }
    isSilent = false
    return run(at: host)
  }

  /// The ticks from before the gap say nothing about the sound after it.
  private mutating func fallSilent() -> Step {
    isSilent = true
    ticks = []
    changedAt = nil
    isFirstCheck = true
    return stand()
  }

  private mutating func run(at host: UInt64) -> Step {
    guard runs else { return .none }
    heldMs = nil
    return wanted(at: host)
  }

  private mutating func stand() -> Step {
    guard let ms = last?.ms, heldMs != ms else { return .none }
    heldMs = ms
    return .hold(ms: ms)
  }
}
