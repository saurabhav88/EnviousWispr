import AppKit
import CoreGraphics
import EnviousWisprCore
import Testing

@testable import EnviousWisprAppKit

/// #5456: the Setup lips' moves, baked from the approved mockup.
///
/// **Product Outcome.** When these fail, the user sees a Setup move that twitches at its
/// loop, bars smeared into one block, a wrong routine for a page, or lips drawn outside
/// their box. Expected numbers are typed from the approved table and mockup
/// (`docs/mockups/2026-12-17-setup-lips-moves/`), never computed with the code under test.
@Suite(.tags(.productOutcome))
struct RainbowLipsMovesTests {

  private static let logoUpper: [CGFloat] = [5, 8, 12, 9, 6, 9, 12, 8, 5]
  private static let logoLower: [CGFloat] = [5, 9, 12, 15, 17, 15, 12, 9, 5]

  private static func routine(_ state: SetupLipsState) throws -> RainbowLipsRoutine {
    try #require(state.routine, "\(state) has no routine")
  }

  // MARK: - The approved table

  /// Drift guard: the README's 23 rows, move names and seconds typed by hand.
  @Test("every Setup state plays the approved routine", .tags(.driftGuard))
  func tableMatchesReadme() throws {
    let expected: [(SetupLipsState, [(RainbowLipsMove, TimeInterval)])] = [
      (.welcome, [(.talk, 2.4), (.bigGrin, 1.6), (.hum, 2.4)]),
      (.languageTyping, [(.hum, 3), (.smirk, 1.2), (.still, 0.8)]),
      (.languageGreeting(beats: 3), [(.greeting(beats: 3), 1.1), (.smile, 1.6), (.still, 0.6)]),
      (.speechFast, [(.zip, 1), (.zip, 1), (.bigGrin, 1.4)]),
      (.speechAccurate, [(.sing, 3.2), (.smile, 1.2)]),
      (.polish, [(.thinking, 2.2), (.chefsKiss, 1.4), (.still, 0.6)]),
      (.downloadsDownloading, [(.drumroll, 2.4), (.thinking, 2)]),
      (.downloadsProblem, [(.oops, 1.8), (.still, 1.6)]),
      (.permissionsWaiting, [(.still, 1.6), (.yawn, 2.6), (.hum, 2)]),
      (.permissionsMicOn, [(.gasp, 1.2), (.smile, 1.6)]),
      (.permissionsBothOn, [(.laugh, 1.5), (.dance, 2.5)]),
      (.keyWaiting, [(.doubleTap, 2.6), (.smirk, 1.2)]),
      (.keyHeld, [(.talk, 3)]),
      (.gettingReady, [(.drumroll, 2), (.thinking, 2), (.slowWave, 2)]),
      (.practiceWaiting, [(.doubleTap, 2.6), (.whisper, 2)]),
      (.practiceWorking, [(.thinking, 1.8), (.slowWave, 2)]),
      (.practiceWorked, [(.laugh, 1.5), (.dance, 2.4), (.bigGrin, 1.2)]),
      (.practiceNoSpeech, [(.huh, 1.6), (.still, 1)]),
      (.practiceTryAgain, [(.oops, 1.4), (.smile, 1.4)]),
      (.filmDictating, [(.talk, 3)]),
      (.filmPolishing, [(.thinking, 1.4), (.chefsKiss, 1.4)]),
      (.filmDone, [(.cheer, 1.4), (.dance, 2)]),
    ]
    // 22 routines plus the live microphone: the README's 23 rows.
    #expect(expected.count + 1 == 23)
    #expect(SetupLipsState.practiceListening.routine == nil, "Listening must be the live voice")
    for (state, steps) in expected {
      let routine = try Self.routine(state)
      #expect(routine.steps.map(\.move) == steps.map(\.0), "\(state): wrong moves")
      #expect(routine.steps.map(\.seconds) == steps.map(\.1), "\(state): wrong seconds")
      #expect(routine.playsOnce == (state == .languageGreeting(beats: 3)), "\(state): loop kind")
    }
  }

  /// Drift guard: every page state maps to its README row (plan §3.4), typed by hand.
  @MainActor
  @Test("every page state shows its approved routine", .tags(.driftGuard))
  func pageMapsAreExhaustive() {
    let practice: [(SetupPracticeState, SetupLipsState)] = [
      (.preparing, .practiceWorking), (.waiting, .practiceWaiting),
      (.listening(handsFree: false), .practiceListening),
      (.listening(handsFree: true), .practiceListening), (.transcribing, .practiceWorking),
      (.polishing, .practiceWorking), (.worked, .practiceWorked), (.noSpeech, .practiceNoSpeech),
      (.workedWithoutPolish, .practiceWorked), (.workedBasicCleanup, .practiceWorked),
      (.missedBox(copiedToClipboard: true), .practiceTryAgain),
      (.missedBox(copiedToClipboard: false), .practiceTryAgain),
      (.pipelineFailed, .practiceTryAgain), (.microphoneNotResponding, .practiceNoSpeech),
      (.microphoneOff, .practiceTryAgain), (.accessibilityOff, .practiceTryAgain),
    ]
    #expect(practice.count == 16)
    for (state, lips) in practice { #expect(state.lips == lips, "\(state)") }

    let speech: [(SpeechModelID, SetupLipsState)] = [
      (.parakeet, .speechFast), (.cohereSmall, .speechFast), (.whisper, .speechAccurate),
      (.cohereLarge, .speechAccurate),
    ]
    for (model, lips) in speech { #expect(SetupSpeechScreen.lipsState(model) == lips, "\(model)") }

    let gate = SetupGateScreen.lipsState
    #expect(gate(.downloads, nil) == .downloadsDownloading)
    #expect(gate(.downloads, .download) == .downloadsProblem)
    #expect(gate(.gettingReady, nil) == .gettingReady)
    #expect(gate(.gettingReady, .engine) == .downloadsProblem)
  }

  // MARK: - Loops

  @Test("every loop ends where it starts, so it has no seam")
  func loopHasNoSeam() throws {
    for state in SetupLipsState.allRoutineStates {
      let routine = try Self.routine(state)
      let count = RainbowLipsMoves.frameCount(routine.duration)
      var simulator = RainbowLipsMoves.Simulator()
      _ = simulator.play(routine, frames: count)
      let start = simulator.pose
      _ = simulator.play(routine, frames: count)
      let end = simulator.pose
      let worst =
        zip(
          start.heights + start.centerX + start.anchorY, end.heights + end.centerX + end.anchorY
        ).map { abs($0 - $1) }.max() ?? 0
      #expect(worst < 0.01, "\(state): the loop jumps \(worst) logo units at its seam")
    }
  }

  @Test("bars never touch and never vanish, in every frame of every routine")
  func barsStayReadable() throws {
    for state in SetupLipsState.allRoutineStates {
      let track = RainbowLipsMoves.loop(try Self.routine(state))
      for (n, pose) in track.frames.enumerated() {
        for lip in [0, 9] {
          for i in lip..<(lip + 8) {
            // 4.5-unit bars; the gap between neighbours stays at least 0.75 units.
            let gap = pose.centerX[i + 1] - pose.centerX[i] - 4.5
            #expect(gap >= 0.75, "\(state) frame \(n): bars \(i) and \(i + 1) gap \(gap)")
          }
        }
        #expect(pose.heights.allSatisfy { $0 >= 1.5 }, "\(state) frame \(n): a bar vanished")
      }
    }
  }

  @Test("the chef's kiss squeeze stops at 0.55, so the end bars move in 2.86 units")
  func chefsKissSqueezeIsCapped() throws {
    let track = RainbowLipsMoves.loop(try Self.routine(.polish))
    // Thinking runs 2.2 s; 0.8 s into the kiss the pucker is held at its peak, no pop yet.
    let pose = track.pose(at: 2.2 + 0.8)
    // Upper bar 0's logo center is 6.25, bar 8's is 54.25: each moves 1.3 x 0.55 x 4 inward.
    #expect(abs(pose.centerX[0] - (6.25 + 2.86)) < 0.05, "bar 0 at \(pose.centerX[0])")
    #expect(abs(pose.centerX[8] - (54.25 - 2.86)) < 0.05, "bar 8 at \(pose.centerX[8])")
  }

  @Test("talk lifts the right end of the upper lip first, as the pill does")
  func talkRollsRightToLeft() throws {
    let track = RainbowLipsMoves.intro(try Self.routine(.keyHeld), from: nil, loop: nil)
    func firstLift(_ bar: Int) -> Int? {
      track.frames.firstIndex { $0.heights[bar] > Self.logoUpper[bar] + 0.5 }
    }
    let right = try #require(firstLift(8))
    let left = try #require(firstLift(0))
    #expect(right < left, "bar 8 lifted at frame \(right), bar 0 at \(left)")
  }

  @Test("Rest is the still logo")
  func stillIsTheLogo() {
    let track = RainbowLipsMoves.loop(RainbowLipsRoutine([(.still, 1)]))
    for pose in track.frames {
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

  /// Measurement receipt (#5456 plan §2.5 P2): the box every bar of every routine stays
  /// inside, loops and intros from the logo. The bounds below were measured in chunk 1;
  /// the 64 x 64 logo box is the reference.
  @Test("every bar stays inside the measured box")
  func barsStayInTheMeasuredBox() throws {
    var top = CGFloat.infinity
    var bottom = -CGFloat.infinity
    var left = CGFloat.infinity
    var right = -CGFloat.infinity
    for state in SetupLipsState.allRoutineStates {
      let routine = try Self.routine(state)
      let loop = RainbowLipsMoves.loop(routine)
      let intro = RainbowLipsMoves.intro(routine, from: nil, loop: loop)
      for pose in loop.frames + intro.frames {
        for i in 0..<18 {
          let span = pose.verticalSpan(i)
          top = min(top, span.top)
          bottom = max(bottom, span.bottom)
          left = min(left, pose.centerX[i] - 2.25)
          right = max(right, pose.centerX[i] + 2.25)
        }
      }
    }
    print("RainbowLipsMoves bounds: top \(top) bottom \(bottom) left \(left) right \(right)")
    #expect(top >= Self.measuredBox.top && bottom <= Self.measuredBox.bottom)
    #expect(left >= Self.measuredBox.left && right <= Self.measuredBox.right)
  }

  /// Measured in chunk 1 (top 4.16, bottom 59.08, left 1.44, right 59.06), rounded
  /// outward: every routine stays inside the 64 x 64 logo box, so the lips need no extra room.
  static let measuredBox = (
    top: CGFloat(4), bottom: CGFloat(60), left: CGFloat(1), right: CGFloat(60)
  )
}
