import CoreGraphics
import EnviousWisprCore
import Foundation

// MARK: - RainbowLipsMove

/// #5456: one named mouth move from the approved Setup lips mockup
/// (`docs/mockups/2026-12-17-setup-lips-moves/`).
///
/// A move has up to two parts: a voice level it feeds into the recording pill's
/// Rail (talk, greeting, zip...) and a mouth shape laid on top (smile, pucker,
/// round...). The live voice is not a move: the Practice page uses the pill's
/// own `.voice` motion.
enum RainbowLipsMove: Hashable, Sendable {
  case still
  case slowWave
  case talk
  case whisper
  /// One jump per beat of the greeting, all inside the move's 1.1 s.
  case greeting(beats: Int)
  case zip
  case doubleTap
  case cheer
  case drumroll
  case smile
  case bigGrin
  case laugh
  case chefsKiss
  case gasp
  case yawn
  case hum
  case sing
  case thinking
  case dance
  case smirk
  case oops
  case huh

  /// The parts of a mouth shape, each an amount (0 = none).
  struct Shape: Equatable, Sendable {
    var smile: Double = 0
    var open: Double = 0
    var round: Double = 0
    var pucker: Double = 0
    var wide: Double = 0
    var slide: Double = 0
    var lowerSlide: Double = 0
    var tilt: Double = 0
    var bounce: Double = 0
    var squash: Double = 0
  }

  /// True when the move feeds the Rail. Moves without a level feed silence.
  var hasLevel: Bool { level(at: 0) != nil }

  /// The voice level (0 to 1) the move feeds the Rail at `t` seconds into the
  /// move, or nil when the move has no voice part. Ported from the mockup.
  func level(at t: TimeInterval) -> Double? {
    typealias M = RainbowLipsMouthShape
    switch self {
    case .talk: return M.talk(t)
    case .whisper: return 0.35 * M.talk(t * 1.3)
    case .greeting(let beats):
      let count = max(1, beats)
      let spacing = min(0.3, 1.0 / Double(count))
      return M.hits(
        times: (0..<count).map { Double($0) * spacing },
        amps: Array(repeating: 0.9, count: count), at: M.mod(t, 3))
    case .zip: return M.hits(times: [0], amps: [1], at: M.mod(t, 2))
    case .doubleTap: return M.hits(times: [0, 0.32], amps: [0.85, 0.85], at: M.mod(t, 2.6))
    case .cheer: return M.hits(times: [0, 0.24, 0.5], amps: [1, 0.75, 1], at: M.mod(t, 3.2))
    case .drumroll: return 0.25 + 0.45 * M.hash(floor(t / M.poll))
    default: return nil
    }
  }

  /// The mouth shape at `t` seconds into the move. Ported from the mockup's `fx`.
  func shape(at t: TimeInterval) -> Shape {
    typealias M = RainbowLipsMouthShape
    let punch = M.punch
    switch self {
    case .still, .slowWave, .talk, .greeting, .zip, .doubleTap, .drumroll:
      return Shape()
    case .whisper:
      return Shape(pucker: 0.3)
    case .smile, .cheer:
      return Shape(smile: punch(t, 0.18, 9, 10))
    case .bigGrin:
      let a = punch(t, 0.15, 9, 10)
      return Shape(smile: a, open: 0.3 * a, wide: 0.8 * a)
    case .laugh:
      let beat = M.mod(t, 0.18) / 0.18
      let on = t < 1.3
      return Shape(
        smile: 0.8 * punch(t, 0.15, 9, 10), open: on ? 1.1 * sin(.pi * beat) : 0,
        bounce: on ? 0.5 * sin(.pi * beat) : 0)
    case .chefsKiss:
      let pucker = punch(t, 0.25, 0.85, 1.05)
      let pop = punch(t - 0.85, 0.06, 0.12, 0.45)
      return Shape(open: 0.6 * pop, pucker: 1.2 * pucker, wide: 0.9 * pop)
    case .gasp:
      return Shape(round: 1.2 * punch(t, 0.08, 0.75, 1.1), bounce: 0.4 * punch(t, 0.08, 0.2, 0.4))
    case .yawn:
      let a = punch(t, 0.9, 1.6, 2.3)
      return Shape(round: 1.5 * a, pucker: 0.3 * a)
    case .hum:
      let wave = sin(t * 2 * .pi / 1.6)
      return Shape(pucker: 0.45, slide: 0.6 * wave, tilt: 0.3 * wave)
    case .sing:
      let held = punch(M.mod(t, 1.6), 0.12, 1.2, 1.5)
      return Shape(round: held * (0.8 + 0.12 * sin(t * 36)), bounce: 0.25 * held * sin(t * 36))
    case .thinking:
      return Shape(
        pucker: 0.25, lowerSlide: 0.9 * sin(t * 2 * .pi / 0.8),
        tilt: 0.2 * sin(t * 2 * .pi / 0.8 + 1))
    case .dance:
      let beat = abs(sin(.pi * t / 0.42))
      return Shape(smile: 0.9, wide: 0.3, tilt: 0.8 * sin(.pi * t / 0.84), bounce: 0.9 * beat)
    case .smirk:
      let a = punch(t, 0.15, 9, 10)
      return Shape(smile: 0.4 * a, tilt: 1.2 * a)
    case .oops:
      let a = punch(t, 0.1, 9, 10)
      return Shape(
        smile: -0.5 * punch(t - 0.4, 0.3, 9, 10), wide: 0.4 * a,
        slide: t < 0.5 ? 0.35 * sin(t * 40) : 0, squash: 0.8 * a)
    case .huh:
      let a = punch(t, 0.15, 9, 10)
      return Shape(round: 0.6 * a, tilt: -0.9 * a)
    }
  }
}

// MARK: - RainbowLipsMouthShape

/// The mouth-shape constants and helpers, ported line by line from the approved
/// mockup (`docs/mockups/2026-12-17-setup-lips-moves/index.html`, `fx` and the
/// level functions). Every bar number comes from `RainbowLipsGeometry`.
enum RainbowLipsMouthShape {
  /// The mockup's poll, the same 50 ms the pill polls at.
  static let poll: TimeInterval = 0.05
  /// How fast a bar glides to its target: `1 - exp(-glideRate * dt)` per frame.
  static let glideRate: Double = 28
  /// #5456 G7: the chef's kiss squeezed the bars into one block. The sideways
  /// squeeze stops at this pucker, so neighbours keep a visible gap; the kiss
  /// keeps its full height pucker and pop.
  static let maxSqueeze: Double = 0.55
  /// No bar is ever shorter than this, in logo units.
  static let minHeight: CGFloat = 1.5

  static func mod(_ x: Double, _ m: Double) -> Double {
    let r = fmod(x, m)
    return r < 0 ? r + m : r
  }

  static func hash(_ k: Double) -> Double {
    let s = sin(k * 12.9898 + 3.1) * 43758.5453
    return s - floor(s)
  }

  static func easeOut(_ x: Double) -> Double { 1 - pow(1 - x, 3) }

  static func ease(_ x: Double) -> Double {
    x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
  }

  /// Rise fast by `a`, hold to `h`, glide back to zero by `r`.
  static func punch(_ t: Double, _ a: Double, _ h: Double, _ r: Double) -> Double {
    if t < 0 || t > r { return 0 }
    if t < a { return easeOut(t / a) }
    if t < h { return 1 }
    return 1 - ease((t - h) / (r - h))
  }

  static func talk(_ t: Double) -> Double {
    if mod(t, 3.2) > 2.6 { return 0 }
    let k = floor(t / 0.21)
    let f = mod(t / 0.21, 1)
    return (0.35 + 0.65 * hash(k)) * pow(sin(.pi * f), 0.8)
  }

  static func hits(times: [Double], amps: [Double], at c: Double) -> Double {
    for (time, amp) in zip(times, amps) where c >= time && c < time + poll * 1.5 {
      return amp
    }
    return 0
  }
}

// MARK: - RainbowLipsRoutine

/// A list of moves played in order, each for its seconds, then looped (or, for
/// a one-shot, played once and held).
struct RainbowLipsRoutine: Hashable, Sendable {
  struct Step: Hashable, Sendable {
    let move: RainbowLipsMove
    let seconds: TimeInterval
  }

  let steps: [Step]
  /// Played once from the current pose and held on its last frame; no loop.
  let playsOnce: Bool

  init(_ steps: [(RainbowLipsMove, TimeInterval)], playsOnce: Bool = false) {
    self.steps = steps.map { Step(move: $0.0, seconds: $0.1) }
    self.playsOnce = playsOnce
  }

  var duration: TimeInterval { steps.reduce(0) { $0 + $1.seconds } }

  /// The step playing `t` seconds into the routine (looped), its absolute
  /// index (counting earlier cycles, so a one-move routine restarts each cycle)
  /// and the time into that step.
  func step(at t: TimeInterval) -> (index: Int, move: RainbowLipsMove, moveTime: TimeInterval) {
    let total = duration
    let cycle = floor((t + 1e-9) / total)
    var local = t - cycle * total
    for (i, step) in steps.enumerated() {
      if local + 1e-9 < step.seconds || i == steps.count - 1 {
        return (Int(cycle) * steps.count + i, step.move, max(0, local))
      }
      local -= step.seconds
    }
    return (0, steps[0].move, 0)
  }
}

// MARK: - RainbowLipsMoves

/// #5456: the Setup lips' moves, baked into pose tracks the render server plays.
///
/// A pure simulator of the mockup's `Lips.tick`: every 50 ms it feeds a reading
/// to the recording pill's Rail (`RainbowLipsGeometry.rail`), each bar plays the
/// pill's rise, hold and settle, then the mouth shape is laid on top and every
/// bar glides toward its target. Baking runs once per routine on the main
/// thread; Core Animation plays the result, so a busy main thread cannot freeze
/// it (the #5354 defect).
enum RainbowLipsMoves {

  /// Frames per second of every baked track.
  static let fps: Double = 60

  /// Where all 18 bars are, upper bars left to right then lower bars, in logo
  /// units (y grows DOWN). `anchorY` is the bar's fixed edge: an upper bar's
  /// bottom, a lower bar's top, so height grows away from the middle.
  struct Pose: Equatable, Sendable {
    var heights: [CGFloat]
    var centerX: [CGFloat]
    var anchorY: [CGFloat]

    /// The still logo.
    static let logo: Pose = {
      let bars = RainbowLipsGeometry.upper + RainbowLipsGeometry.lower
      return Pose(
        heights: bars.map(\.h),
        centerX: bars.map { $0.x + RainbowLipsGeometry.barWidth / 2 },
        anchorY: RainbowLipsGeometry.upper.map { $0.y + $0.h } + RainbowLipsGeometry.lower.map(\.y))
    }()

    func interpolated(to other: Pose, _ f: CGFloat) -> Pose {
      func mix(_ a: [CGFloat], _ b: [CGFloat]) -> [CGFloat] {
        zip(a, b).map { $0 + ($1 - $0) * f }
      }
      return Pose(
        heights: mix(heights, other.heights), centerX: mix(centerX, other.centerX),
        anchorY: mix(anchorY, other.anchorY))
    }

    /// The top and bottom of bar `i`, in logo units (y down).
    func verticalSpan(_ i: Int) -> (top: CGFloat, bottom: CGFloat) {
      i < 9 ? (anchorY[i] - heights[i], anchorY[i]) : (anchorY[i], anchorY[i] + heights[i])
    }
  }

  /// Poses sampled at `fps`, first frame at time 0.
  struct Track: Equatable, Sendable {
    var frames: [Pose]

    var duration: TimeInterval { Double(max(frames.count - 1, 0)) / RainbowLipsMoves.fps }

    /// The pose at `t` seconds, interpolated between frames and clamped to the ends.
    func pose(at t: TimeInterval) -> Pose {
      guard let first = frames.first else { return .logo }
      let position = max(0, t) * RainbowLipsMoves.fps
      let index = Int(floor(position))
      guard index + 1 < frames.count else { return frames.last ?? first }
      return frames[index].interpolated(to: frames[index + 1], CGFloat(position - Double(index)))
    }
  }

  /// Frames in `seconds`, rounded to the 60 Hz grid.
  static func frameCount(_ seconds: TimeInterval) -> Int { Int((seconds * fps).rounded()) }

  /// The routine's seamless loop: one warm-up cycle from rest, then one
  /// recorded cycle. Its last frame IS its first, so the loop has no seam.
  static func loop(_ routine: RainbowLipsRoutine) -> Track {
    let count = frameCount(routine.duration)
    var simulator = Simulator()
    _ = simulator.play(routine, frames: count)
    var frames = [simulator.pose] + simulator.play(routine, frames: count)
    frames[count] = frames[0]
    return Track(frames: frames)
  }

  /// One pass of the routine starting from `start` (the pose on screen now), so
  /// a state change glides rather than jumps. Unless the routine plays once, its
  /// last frame is the loop's first frame, so the loop takes over seamlessly.
  static func intro(_ routine: RainbowLipsRoutine, from start: Pose?, loop: Track?) -> Track {
    let count = frameCount(routine.duration)
    var simulator = Simulator(start: start ?? .logo)
    var frames = [simulator.pose] + simulator.play(routine, frames: count)
    if let first = loop?.frames.first { frames[count] = first }
    return Track(frames: frames)
  }

  // MARK: Simulator

  /// The mockup's `Lips` object, stepped at a fixed rate. State carries across
  /// `play` calls, so the film plays beat after beat as one continuous mouth.
  struct Simulator: Sendable {
    private struct Reading: Sendable {
      let from: CGFloat
      let to: CGFloat
      let start: TimeInterval
    }

    private let bars = RainbowLipsGeometry.upper + RainbowLipsGeometry.lower
    private var now: TimeInterval = 0
    private var lastPoll = -1
    private var history: [AudioLevelSample] = []
    private var readings: [Reading?] = Array(repeating: nil, count: 18)
    private var lipReading: Reading?
    private var gap: CGFloat = 0
    private var height: [CGFloat]
    private var dx: [CGFloat] = Array(repeating: 0, count: 18)
    private var dy: [CGFloat] = Array(repeating: 0, count: 18)
    private var move: RainbowLipsMove = .still

    init(start: Pose = .logo) {
      let logo = Pose.logo
      height = start.heights
      dx = zip(start.centerX, logo.centerX).map { $0 - $1 }
      dy = zip(start.anchorY, logo.anchorY).map { $0 - $1 }
    }

    var pose: Pose {
      let logo = Pose.logo
      return Pose(
        heights: height,
        centerX: zip(logo.centerX, dx).map { $0 + $1 },
        anchorY: (0..<18).map { i in
          logo.anchorY[i] + dy[i] + (i < 9 ? -gap / 2 : gap / 2)
        })
    }

    /// Plays `frames` frames of `routine` from its start. `timeScale` above 1
    /// slows everything (moves, glide and Rail) down; below 1 speeds it up.
    mutating func play(
      _ routine: RainbowLipsRoutine, frames: Int, timeScale: Double = 1
    ) -> [Pose] {
      guard frames > 0 else { return [] }
      let dt = 1 / (fps * timeScale)
      var segment = -1
      var out: [Pose] = []
      out.reserveCapacity(frames)
      for frame in 1...frames {
        let routineTime = Double(frame) * dt
        let step = routine.step(at: routineTime)
        if step.index != segment {
          segment = step.index
          set(step.move)
        }
        tick(dt: dt, moveTime: step.moveTime)
        out.append(pose)
      }
      return out
    }

    /// The mockup's `set`: the Rail's history clears only when the voice part changes.
    private mutating func set(_ newMove: RainbowLipsMove) {
      if !Self.sameLevel(move, newMove) {
        history = []
        lastPoll = -1
      }
      move = newMove
    }

    private static func sameLevel(_ a: RainbowLipsMove, _ b: RainbowLipsMove) -> Bool {
      if !a.hasLevel && !b.hasLevel { return true }
      return a == b
    }

    private func value(_ reading: Reading?, rest: CGFloat) -> CGFloat {
      guard let reading else { return rest }
      let p = (now - reading.start) / RainbowLipsGeometry.settleSeconds
      if p >= 1 { return rest }
      let rise = RainbowLipsGeometry.riseKeyTime
      let hold = RainbowLipsGeometry.holdKeyTime
      if p < rise {
        return reading.from
          + (reading.to - reading.from) * CGFloat(RainbowLipsMouthShape.easeOut(p / rise))
      }
      if p < hold { return reading.to }
      return reading.to
        + (rest - reading.to) * CGFloat(RainbowLipsMouthShape.ease((p - hold) / (1 - hold)))
    }

    private mutating func tick(dt: TimeInterval, moveTime t: TimeInterval) {
      now += dt
      let poll = Int(floor(now / RainbowLipsMouthShape.poll + 1e-9))
      if poll != lastPoll {
        lastPoll = poll
        pollRail(at: Double(poll) * RainbowLipsMouthShape.poll, moveTime: t)
      }

      let shape = move.shape(at: t)
      let glide = CGFloat(1 - exp(-dt * RainbowLipsMouthShape.glideRate))
      let separation =
        value(lipReading, rest: 0) + CGFloat(4 * shape.open + 5 * shape.round + shape.pucker)
      gap += (separation - gap) * glide

      for i in 0..<18 {
        let isUpper = i < 9
        let bar = i % 9
        let c = Double(bar - 4) / 4
        let ac = abs(c)
        let env = Double(RainbowLipsGeometry.envelope[bar])
        var h: Double
        if move == .slowWave {
          h = Double(RainbowLipsGeometry.softHeight(bar: bar, lower: !isUpper, t: t))
        } else {
          h = Double(value(readings[i], rest: bars[i].h))
        }
        h += (isUpper ? 3 : 4) * shape.open * env
        h *= 1 - 0.5 * shape.round * (1 - ac)
        h += 3 * shape.round * ac
        h += 3 * shape.pucker * (1 - ac) - h * 0.4 * shape.pucker * ac
        h *= 1 - 0.25 * shape.wide - 0.55 * shape.squash
        if !isUpper { h += 2 * shape.smile * (1 - ac) }
        h += 1.5 * shape.tilt * c * (isUpper ? 1 : 0.5)
        let targetY =
          -4 * shape.smile * c * c + 1.2 * shape.smile - 3 * shape.tilt * c - 4 * shape.bounce
        let offset = Double(bar - 4)
        let targetX =
          -1.3 * min(shape.pucker, RainbowLipsMouthShape.maxSqueeze) * offset
          + 0.8 * shape.wide * offset + 4 * shape.slide + (isUpper ? 0 : 4 * shape.lowerSlide)
        height[i] += (max(RainbowLipsMouthShape.minHeight, CGFloat(h)) - height[i]) * glide
        dy[i] += (CGFloat(targetY) - dy[i]) * glide
        dx[i] += (CGFloat(targetX) - dx[i]) * glide
      }
    }

    /// One 50 ms reading into the pill's Rail, as `RainbowLipsLayerView.feed`
    /// and `sendRail` do, with each bar's reading kept for its settle.
    private mutating func pollRail(at time: TimeInterval, moveTime t: TimeInterval) {
      let level = move.level(at: t) ?? 0
      if let last = history.last, time - last.capturedAt >= RainbowLipsGeometry.gapSeconds {
        history.removeAll()
      }
      history.append(AudioLevelSample(level: Float(level), capturedAt: time))
      history.removeAll { $0.capturedAt < time - RainbowLipsGeometry.historySeconds }

      let rail = RainbowLipsGeometry.rail(history: history)
      for (i, target) in (rail.upper + rail.lower).enumerated() {
        let rest = bars[i].h
        let current = value(readings[i], rest: rest)
        if abs(target - rest) > 0.1 || abs(current - rest) > 0.1 {
          readings[i] = Reading(from: current, to: target, start: now)
        }
      }
      let current = value(lipReading, rest: 0)
      if rail.separation > 0.1 || abs(current) > 0.1 {
        lipReading = Reading(from: current, to: rail.separation, start: now)
      }
    }
  }
}
