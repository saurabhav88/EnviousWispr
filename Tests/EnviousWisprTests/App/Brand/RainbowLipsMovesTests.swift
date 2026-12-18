import AppKit
import CoreGraphics
import EnviousWisprCore
import Testing

@testable import EnviousWisprAppKit

/// #5456: the Setup lips' moves, baked from the approved mockup.
///
/// **Product Outcome.** When these fail, the user sees Setup lips that jump into the calm
/// wave, a ripple no bigger than the wave, bars smeared into one block, a page that moves
/// when it should rest, or lips drawn outside their box. Expected numbers are typed from the
/// approved mockup (`docs/mockups/2026-12-17-setup-lips-moves/`) and the founder's calm
/// review (2026-12-18), never computed with the code under test.
@Suite(.tags(.productOutcome))
struct RainbowLipsMovesTests {

  private static let logoUpper: [CGFloat] = [5, 8, 12, 9, 6, 9, 12, 8, 5]
  private static let logoLower: [CGFloat] = [5, 9, 12, 15, 17, 15, 12, 9, 5]

  private static func routine(_ state: SetupLipsState) throws -> RainbowLipsRoutine {
    try #require(state.routine, "\(state) has no routine")
  }

  // MARK: - The calm map

  /// Drift guard: every Setup page rests on the soft rail; only three moments play a move,
  /// typed by hand from the founder's calm review.
  @Test("Setup plays only the greeting, the ripple and the big grin", .tags(.driftGuard))
  func stateTable() throws {
    let expected: [(SetupLipsState, [(RainbowLipsMove, TimeInterval)])] = [
      (.calm, []),
      (.greeting(beats: 3, take: 1), [(.greeting(beats: 3), 1.1)]),
      (.ripple(take: 1), [(.ripple, 0.8)]),
      (.worked, [(.bigGrin, 1.2)]),
    ]
    #expect(SetupLipsState.listening.routine == nil, "Listening must be the live voice")
    for (state, steps) in expected {
      let routine = try Self.routine(state)
      #expect(routine.steps.map(\.move) == steps.map(\.0), "\(state): wrong moves")
      #expect(routine.steps.map(\.seconds) == steps.map(\.1), "\(state): wrong seconds")
    }
    #expect(SetupLipsState.ripple(take: 2).take == 2)
    #expect(SetupLipsState.greeting(beats: 1, take: 4).take == 4)
  }

  /// Drift guard: every page state maps to its row (plan §3.4), typed by hand.
  @MainActor
  @Test("every page state rests calm except listening and it worked", .tags(.driftGuard))
  func pageMapsAreExhaustive() {
    let practice: [(SetupPracticeState, SetupLipsState)] = [
      (.preparing, .calm), (.waiting, .calm),
      (.listening(handsFree: false), .listening),
      (.listening(handsFree: true), .listening), (.transcribing, .calm),
      (.polishing, .calm), (.worked, .worked), (.noSpeech, .calm),
      (.workedWithoutPolish, .worked), (.workedBasicCleanup, .worked),
      (.missedBox(copiedToClipboard: true), .calm),
      (.missedBox(copiedToClipboard: false), .calm),
      (.pipelineFailed, .calm), (.microphoneNotResponding, .calm),
      (.microphoneOff, .calm), (.accessibilityOff, .calm),
    ]
    #expect(practice.count == 16)
    for (state, lips) in practice { #expect(state.lips == lips, "\(state)") }

    // A model page appears calm; each pick after that is one ripple with its own take.
    #expect(SetupLipsState.selection(changes: 0) == .calm)
    #expect(SetupLipsState.selection(changes: 1) == .ripple(take: 1))
    #expect(SetupLipsState.selection(changes: 7) == .ripple(take: 7))
  }

  // MARK: - One-shots

  /// Every Setup one-shot, the greeting at the mockup's beat counts.
  private static let oneShots: [SetupLipsState] = [
    .calm, .greeting(beats: 1, take: 1), .greeting(beats: 3, take: 1),
    .greeting(beats: 5, take: 1), .ripple(take: 1), .worked,
  ]

  @Test("every one-shot settles into the soft rail's first frame with no jump")
  func oneShotEndsOnTheSoftRail() throws {
    for state in Self.oneShots {
      let track = RainbowLipsMoves.oneShot(try Self.routine(state), from: .logo)
      let routine = try Self.routine(state)
      // The move, then one soft-rail period.
      #expect(abs(track.duration - (routine.duration + 1.4)) < 1.0 / 60, "\(state) duration")
      let last = try #require(track.frames.last)
      let beforeLast = track.frames[track.frames.count - 2]
      for bar in 0..<9 {
        let upper = RainbowLipsGeometry.softHeight(bar: bar, lower: false, t: 0)
        let lower = RainbowLipsGeometry.softHeight(bar: bar, lower: true, t: 0)
        #expect(last.heights[bar] == upper && last.heights[9 + bar] == lower, "\(state) bar \(bar)")
      }
      #expect(last.centerX == RainbowLipsMoves.Pose.logo.centerX)
      #expect(last.anchorY == RainbowLipsMoves.Pose.logo.anchorY)
      let jump =
        zip(
          beforeLast.heights + beforeLast.centerX + beforeLast.anchorY,
          last.heights + last.centerX + last.anchorY
        ).map { abs($0 - $1) }.max() ?? 0
      #expect(jump < 0.25, "\(state): the soft rail takes over with a \(jump)-unit jump")
    }
  }

  @Test("a one-shot starts from the pose on screen")
  func oneShotStartsFromTheScreen() throws {
    var open = RainbowLipsMoves.Pose.logo
    open.heights[4] = 16
    let track = RainbowLipsMoves.oneShot(try Self.routine(.ripple(take: 1)), from: open)
    #expect(track.frames.first == open)
    // One 60 Hz frame later the bar has glided only part of the way back.
    #expect(track.frames[1].heights[4] > 12 && track.frames[1].heights[4] < 16)
  }

  @Test("the ripple rolls right to left and stands far taller than the calm wave")
  func rippleIsOneStrongWave() throws {
    let track = RainbowLipsMoves.oneShot(try Self.routine(.ripple(take: 1)), from: .logo)
    let rippleFrames = track.frames.prefix(RainbowLipsMoves.frameCount(0.8) + 1)
    func peak(_ bar: Int) -> (frame: Int, rise: CGFloat) {
      let rises = rippleFrames.map { $0.heights[bar] - Self.logoUpper[bar] }
      let best = rises.max() ?? 0
      return (rises.firstIndex(of: best) ?? 0, best)
    }
    // The calm wave lifts the middle upper bar at most 0.5 x 10 = 5 units.
    #expect(peak(4).rise > 8, "the ripple lifts the middle bar only \(peak(4).rise) units")
    #expect(peak(8).frame < peak(4).frame && peak(4).frame < peak(0).frame, "not right to left")
    // One wave: after it has passed, the bars are back near the logo before the tail starts.
    let settled = track.pose(at: 0.8)
    #expect(settled.heights[8] - Self.logoUpper[8] < 1.5, "bar 8 still up at the end of the ripple")
  }

  @Test("bars never touch and never vanish, in any one-shot or the film")
  func barsStayReadable() throws {
    var tracks = try Self.oneShots.map {
      ("\($0)", RainbowLipsMoves.oneShot(try Self.routine($0), from: .logo))
    }
    tracks.append(("film", FilmScript.lipsTrack))
    for (name, track) in tracks {
      for (n, pose) in track.frames.enumerated() {
        for lip in [0, 9] {
          for i in lip..<(lip + 8) {
            // 4.5-unit bars; the gap between neighbours stays at least 0.75 units.
            let gap = pose.centerX[i + 1] - pose.centerX[i] - 4.5
            #expect(gap >= 0.75, "\(name) frame \(n): bars \(i) and \(i + 1) gap \(gap)")
          }
        }
        #expect(pose.heights.allSatisfy { $0 >= 1.5 }, "\(name) frame \(n): a bar vanished")
      }
    }
  }

  @Test("the film's chef's kiss squeeze stops at 0.55, so the end bars move in 2.86 units")
  func chefsKissSqueezeIsCapped() {
    var simulator = RainbowLipsMoves.Simulator()
    // Thinking runs 1.4 s; 0.8 s into the kiss the pucker is held at its peak, no pop yet.
    let frames = simulator.play(
      FilmLipsMood.polishing.routine, frames: RainbowLipsMoves.frameCount(1.4 + 0.8))
    let pose = frames[frames.count - 1]
    // Upper bar 0's logo center is 6.25, bar 8's is 54.25: each moves 1.3 x 0.55 x 4 inward.
    #expect(abs(pose.centerX[0] - (6.25 + 2.86)) < 0.05, "bar 0 at \(pose.centerX[0])")
    #expect(abs(pose.centerX[8] - (54.25 - 2.86)) < 0.05, "bar 8 at \(pose.centerX[8])")
  }

  @Test("talk lifts the right end of the upper lip first, as the pill does")
  func talkRollsRightToLeft() throws {
    var simulator = RainbowLipsMoves.Simulator()
    let frames = simulator.play(FilmLipsMood.dictating.routine, frames: 180)
    func firstLift(_ bar: Int) -> Int? {
      frames.firstIndex { $0.heights[bar] > Self.logoUpper[bar] + 0.5 }
    }
    let right = try #require(firstLift(8))
    let left = try #require(firstLift(0))
    #expect(right < left, "bar 8 lifted at frame \(right), bar 0 at \(left)")
  }

  @Test("Rest is the still logo")
  func stillIsTheLogo() {
    var simulator = RainbowLipsMoves.Simulator()
    for pose in simulator.play(RainbowLipsRoutine([(.still, 1)]), frames: 60) {
      #expect(pose.heights == Self.logoUpper + Self.logoLower)
      #expect(pose == .logo)
    }
  }

  @Test("a greeting jumps once per beat, all inside its 1.1 s")
  func greetingHitsEachBeat() {
    for beats in [1, 5] {
      let move = RainbowLipsMove.greeting(beats: beats)
      // Read the level on a fine grid and count rising edges.
      var hits: [Double] = []
      var wasOn = false
      for k in 0..<1100 {
        let t = Double(k) / 1000
        let on = (move.level(at: t) ?? 0) > 0
        if on && !wasOn { hits.append(t) }
        wasOn = on
      }
      #expect(hits.count == beats, "\(beats) beats gave \(hits.count) jumps")
      #expect(hits.allSatisfy { $0 < 1.1 }, "a jump fell after the move ends: \(hits)")
    }
  }

  // MARK: - Premise P2: how far the bars reach

  /// Measurement receipt (#5456 plan §2.5 P2): the box every bar of every one-shot and the
  /// film stays inside. The 64 x 64 logo box is the reference.
  @Test("every bar stays inside the measured box")
  func barsStayInTheMeasuredBox() throws {
    var top = CGFloat.infinity
    var bottom = -CGFloat.infinity
    var left = CGFloat.infinity
    var right = -CGFloat.infinity
    var poses = FilmScript.lipsTrack.frames
    for state in Self.oneShots {
      poses += RainbowLipsMoves.oneShot(try Self.routine(state), from: .logo).frames
    }
    for pose in poses {
      for i in 0..<18 {
        let span = pose.verticalSpan(i)
        top = min(top, span.top)
        bottom = max(bottom, span.bottom)
        left = min(left, pose.centerX[i] - 2.25)
        right = max(right, pose.centerX[i] + 2.25)
      }
    }
    print("RainbowLipsMoves bounds: top \(top) bottom \(bottom) left \(left) right \(right)")
    #expect(top >= Self.measuredBox.top && bottom <= Self.measuredBox.bottom)
    #expect(left >= Self.measuredBox.left && right <= Self.measuredBox.right)
  }

  /// Measured 2026-12-18 after the calm review (top 3.74, was 4.16 with the old routines;
  /// bottom 59.08, left 1.44, right 59.06), rounded outward: every move stays inside the
  /// 64 x 64 logo box, so the lips need no extra room.
  static let measuredBox = (
    top: CGFloat(3.5), bottom: CGFloat(60), left: CGFloat(1), right: CGFloat(60)
  )
}
