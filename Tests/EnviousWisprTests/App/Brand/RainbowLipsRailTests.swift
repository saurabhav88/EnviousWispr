import AppKit
import EnviousWisprCore
import QuartzCore
import Testing

@testable import EnviousWisprAppKit

/// #5354: the rainbow lips in motion.
///
/// **Product Outcome.** When these fail, the user sees the recording pill's lips stuck
/// open, rolling the wrong way, replaying an old loud word, moving under Reduce Motion,
/// or the waiting screens' wave out of step.
///
/// **Reads committed animations, not pixels.** Core Animation's presentation frames are
/// not reachable from an off-screen render, so the layers' own animation lists are the
/// evidence. Expected numbers are written out from the approved decisions (#5354 plan
/// §3.2), never computed with the code under test.
@MainActor
@Suite(.tags(.productOutcome))
struct RainbowLipsRailTests {

  init() { _ = NSApplication.shared }

  // MARK: - Helpers

  private static func sample(_ level: Float, at time: TimeInterval) -> AudioLevelSample {
    AudioLevelSample(level: level, capturedAt: time)
  }

  /// One loud reading at `loudAt`, then quiet readings every 60 ms through `through`.
  private static func history(
    loudAt: TimeInterval, quietThrough: TimeInterval
  ) -> [AudioLevelSample] {
    var out = [sample(1, at: loudAt)]
    var t = loudAt + 0.06
    while t <= quietThrough + 0.0001 {
      out.append(sample(0, at: t))
      t += 0.06
    }
    return out
  }

  /// The logo's bar heights, upper then lower, in logo units (the approved bar table).
  private static let logoUpper: [CGFloat] = [5, 8, 12, 9, 6, 9, 12, 8, 5]
  private static let logoLower: [CGFloat] = [5, 9, 12, 15, 17, 15, 12, 9, 5]

  private static func lifted(_ pose: [CGFloat], _ logo: [CGFloat]) -> [Int] {
    zip(pose, logo).enumerated().compactMap { abs($1.0 - $1.1) > 0.001 ? $0 : nil }
  }

  private static func keyframes(_ layer: CALayer, _ key: String) -> CAKeyframeAnimation? {
    layer.animation(forKey: key) as? CAKeyframeAnimation
  }

  private static func values(_ animation: CAKeyframeAnimation?) -> [CGFloat] {
    (animation?.values ?? []).compactMap { ($0 as? NSNumber).map { CGFloat($0.doubleValue) } }
  }

  // MARK: - 1. Rail direction

  @Test("a new loud reading lifts the rightmost upper bar only, and the lips part")
  func newestReadingLiftsTheRightEnd() {
    let pose = RainbowLipsGeometry.rail(history: [Self.sample(1, at: 10)])
    #expect(Self.lifted(pose.upper, Self.logoUpper) == [8])
    #expect(Self.lifted(pose.lower, Self.logoLower).isEmpty, "the lower lip lags the upper")
    // Upper gain 10 at the end bar's envelope 0.62: 5 + 6.2.
    #expect(abs(pose.upper[8] - 11.2) < 0.001)
    #expect(abs(pose.separation - 1.6) < 0.001)
  }

  @Test("the same loud reading 480 ms later has rolled to the leftmost upper bar")
  func theWaveRollsRightToLeft() {
    let pose = RainbowLipsGeometry.rail(
      history: Self.history(loudAt: 10, quietThrough: 10.48))
    #expect(Self.lifted(pose.upper, Self.logoUpper) == [0])
    #expect(pose.separation == 0, "the newest reading is quiet, so the lips are together")
  }

  @Test("the lower lip shows what the upper lip showed 120 ms earlier")
  func theLowerLipLags() {
    let pose = RainbowLipsGeometry.rail(
      history: Self.history(loudAt: 10, quietThrough: 10.12))
    #expect(Self.lifted(pose.upper, Self.logoUpper) == [6])
    #expect(Self.lifted(pose.lower, Self.logoLower) == [8])
    // Lower gain 9 at the end bar's envelope 0.62: 5 + 5.58.
    #expect(abs(pose.lower[8] - 10.58) < 0.001)
  }

  // MARK: - 2. Never stuck open

  @Test("every reading ends at the logo, and the bars' own heights never leave it")
  func everyReadingEndsAtTheLogo() throws {
    let size: CGFloat = 64
    let view = RainbowLipsLayerView(size: size)
    view.apply(motion: .voice(Self.sample(1, at: 1)), reduceMotion: false)
    let bars = view.upperBars + view.lowerBars
    try #require(bars.count == 18)
    let logo = Self.logoUpper + Self.logoLower
    for (bar, height) in zip(bars, logo) {
      #expect(abs(bar.bounds.height - height) < 0.001, "a bar's model height left the logo")
      let animation = try #require(Self.keyframes(bar, RainbowLipsLayerView.railKey))
      #expect(animation.keyPath == "bounds.size.height")
      #expect(animation.duration == 0.5)
      #expect(abs((Self.values(animation).last ?? -1) - height) < 0.001)
    }
    for lip in [view.upperLip, view.lowerLip] {
      let animation = try #require(Self.keyframes(lip, RainbowLipsLayerView.railKey))
      #expect(animation.keyPath == "position.y")
      #expect(abs((Self.values(animation).last ?? -1) - lip.position.y) < 0.001)
    }
  }

  // MARK: - 3. Fresh readings only

  @Test("one reading polled again and again moves the lips once")
  func aRepeatedReadingCommitsOnce() {
    let view = RainbowLipsLayerView(size: 64)
    let loud = Self.sample(1, at: 1)
    for _ in 0..<5 { view.apply(motion: .voice(loud), reduceMotion: false) }
    #expect(view.commitCount == 1)
  }

  @Test("fresh loud readings keep the lips moving")
  func freshReadingsKeepCommitting() {
    let view = RainbowLipsLayerView(size: 64)
    for k in 0..<5 {
      view.apply(motion: .voice(Self.sample(1, at: 1 + Double(k) * 0.05)), reduceMotion: false)
    }
    #expect(view.commitCount == 5)
  }

  @Test("a reading after a 150 ms gap starts a new wave, so old loud words never replay")
  func aGapClearsTheHistory() throws {
    let view = RainbowLipsLayerView(size: 64)
    view.apply(motion: .voice(Self.sample(1, at: 1.0)), reduceMotion: false)
    view.apply(motion: .voice(Self.sample(1, at: 1.06)), reduceMotion: false)
    view.apply(motion: .voice(Self.sample(1, at: 1.30)), reduceMotion: false)
    // Without the gap rule, upper bar 7 would still show the reading at 1.06.
    let bar7 = try #require(Self.keyframes(view.upperBars[7], RainbowLipsLayerView.railKey))
    #expect(abs(Self.values(bar7)[1] - Self.logoUpper[7]) < 0.001)
    let bar8 = try #require(Self.keyframes(view.upperBars[8], RainbowLipsLayerView.railKey))
    #expect(Self.values(bar8)[1] > Self.logoUpper[8] + 1)
  }

  @Test("silence sends nothing once the lips are back at the logo")
  func silenceAfterRestCommitsNothing() throws {
    let view = RainbowLipsLayerView(size: 64)
    view.apply(motion: .voice(Self.sample(0, at: 1)), reduceMotion: false)
    #expect(view.commitCount == 0, "a quiet first reading moved the lips")

    view.apply(motion: .voice(Self.sample(1, at: 2)), reduceMotion: false)
    var t = 2.05
    while t < 3.0 {
      view.apply(motion: .voice(Self.sample(0, at: t)), reduceMotion: false)
      t += 0.05
    }
    let settled = view.commitCount
    let last = try #require(Self.keyframes(view.upperBars[0], RainbowLipsLayerView.railKey))
    #expect(abs(Self.values(last)[1] - Self.logoUpper[0]) < 0.001, "the last send was not rest")
    for k in 0..<5 {
      view.apply(motion: .voice(Self.sample(0, at: 3.0 + Double(k) * 0.05)), reduceMotion: false)
    }
    #expect(view.commitCount == settled, "quiet readings at rest still reached the render server")
  }

  // MARK: - 4. Reduce Motion

  @Test("under Reduce Motion the bars hold still and glow with the voice, then go dark")
  func reduceMotionGlowsInsteadOfMoving() throws {
    let view = RainbowLipsLayerView(size: 64)
    view.apply(motion: .voice(Self.sample(1, at: 1)), reduceMotion: true)
    for layer in view.upperBars + view.lowerBars + [view.upperLip, view.lowerLip] {
      for key in layer.animationKeys() ?? [] {
        let path = (layer.animation(forKey: key) as? CAPropertyAnimation)?.keyPath
        #expect(path != "bounds.size.height" && path != "position.y", "\(path ?? "") moved")
      }
    }
    for bar in view.upperBars + view.lowerBars {
      let glow = try #require(Self.keyframes(bar, RainbowLipsLayerView.glowKey))
      #expect(glow.keyPath == "shadowOpacity")
      #expect(Self.values(glow)[1] > 0.5, "a full-voice reading lit a dim glow")
      #expect(Self.values(glow).last == 0)
    }
  }

  // MARK: - 7 and 8. Which lips the Capsule draws

  @Test("the Capsule draws grey lips for a silent mic, moving lips live, still lips in a picture")
  func capsuleLipsChoice() {
    typealias Pill = RecordingOverlayView
    #expect(Pill.capsuleLipsKind(isMicSilent: true, hasVoiceReader: true) == .silent)
    #expect(Pill.capsuleLipsKind(isMicSilent: true, hasVoiceReader: false) == .silent)
    #expect(Pill.capsuleLipsKind(isMicSilent: false, hasVoiceReader: true) == .voice)
    #expect(Pill.capsuleLipsKind(isMicSilent: false, hasVoiceReader: false) == .still)
  }

  // MARK: - 9. Soft rail

  @Test("the soft rail is one seamless repeating wave per bar, all started together")
  func softRailIsOneLoopPerBar() throws {
    let view = RainbowLipsLayerView(size: 64)
    view.apply(motion: .softRail, reduceMotion: false)
    let bars = view.upperBars + view.lowerBars
    try #require(bars.count == 18)
    var beginTimes: Set<CFTimeInterval> = []
    for bar in bars {
      #expect(bar.animationKeys() == [RainbowLipsLayerView.softKey])
      let wave = try #require(Self.keyframes(bar, RainbowLipsLayerView.softKey))
      #expect(wave.duration == 1.4)
      #expect(wave.repeatCount == .infinity)
      #expect(wave.timeOffset == 0)
      let values = Self.values(wave)
      #expect(abs((values.first ?? 0) - (values.last ?? 1)) < 0.001, "the loop has a seam")
      beginTimes.insert(wave.beginTime)
    }
    #expect(beginTimes.count == 1, "the bars started at \(beginTimes.count) different times")
  }

  /// Decision 9: period 1.4 s, the peak steps one bar left every 0.12 s, and the lower
  /// lip follows its upper bar by 0.12 s. Bar 8's upper peak is mid-period, 0.70 s.
  @Test("the soft wave rolls right to left, the lower lip 0.12 s behind")
  func softRailRollsRightToLeft() {
    let upperPeaks: [Double] = [0.26, 0.14, 0.02, 1.30, 1.18, 1.06, 0.94, 0.82, 0.70]
    let lowerPeaks: [Double] = [0.38, 0.26, 0.14, 0.02, 1.30, 1.18, 1.06, 0.94, 0.82]
    func peak(bar: Int, lower: Bool) -> Double {
      var best = (t: 0.0, gain: CGFloat(-1))
      for k in 0..<1400 {
        let t = Double(k) * 0.001
        let gain = RainbowLipsGeometry.softGain(bar: bar, lower: lower, t: t)
        if gain > best.gain { best = (t, gain) }
      }
      return best.t
    }
    for bar in 0..<9 {
      #expect(abs(peak(bar: bar, lower: false) - upperPeaks[bar]) < 0.002, "upper bar \(bar)")
      #expect(abs(peak(bar: bar, lower: true) - lowerPeaks[bar]) < 0.002, "lower bar \(bar)")
    }
  }

  @Test("the soft rail does not move under Reduce Motion")
  func softRailHoldsStillUnderReduceMotion() {
    let view = RainbowLipsLayerView(size: 64)
    view.apply(motion: .softRail, reduceMotion: true)
    for layer in view.upperBars + view.lowerBars {
      #expect(layer.animationKeys() == nil || layer.animationKeys() == [])
    }
  }

  @Test("changing the motion clears the old one first, so two never mix")
  func changingMotionClearsTheOld() {
    let view = RainbowLipsLayerView(size: 64)
    view.apply(motion: .softRail, reduceMotion: false)
    view.apply(motion: .voice(Self.sample(1, at: 1)), reduceMotion: false)
    for bar in view.upperBars + view.lowerBars {
      #expect(bar.animation(forKey: RainbowLipsLayerView.softKey) == nil)
      #expect(bar.animation(forKey: RainbowLipsLayerView.railKey) != nil)
    }
  }


  // MARK: - #5456 Setup routines and film poses

  private static let polish = RainbowLipsRoutine([(.thinking, 2.2), (.chefsKiss, 1.4), (.still, 0.6)])

  private static func group(_ layer: CALayer, _ key: String) -> CAAnimationGroup? {
    layer.animation(forKey: key) as? CAAnimationGroup
  }

  private static func track(_ group: CAAnimationGroup?, _ keyPath: String) -> [CGFloat] {
    let animation = group?.animations?.first { ($0 as? CAKeyframeAnimation)?.keyPath == keyPath }
    return values(animation as? CAKeyframeAnimation)
  }

  @Test("a routine runs on the render server: an intro group, then a repeating loop group")
  func routineIsTwoGroupsPerBar() throws {
    let view = RainbowLipsLayerView(size: 64)
    view.apply(motion: .routine(Self.polish), reduceMotion: false)
    let bars = view.upperBars + view.lowerBars
    let introBegin = try #require(Self.group(bars[0], RainbowLipsLayerView.movesIntroKey)).beginTime
    for (i, bar) in bars.enumerated() {
      let intro = try #require(Self.group(bar, RainbowLipsLayerView.movesIntroKey), "bar \(i)")
      let loop = try #require(Self.group(bar, RainbowLipsLayerView.movesLoopKey), "bar \(i)")
      for group in [intro, loop] {
        let paths = (group.animations ?? []).compactMap { ($0 as? CAKeyframeAnimation)?.keyPath }
        #expect(paths == ["bounds.size.height", "position.x", "position.y"], "bar \(i): \(paths)")
      }
      #expect(loop.repeatCount == .infinity)
      // The pass removes itself when the loop takes over; it holds nothing on.
      #expect(intro.isRemovedOnCompletion && intro.fillMode == .removed, "bar \(i) pass lingers")
      #expect(intro.beginTime == introBegin, "bar \(i) starts apart from the others")
      // The polish routine is 4.2 s: the loop starts exactly when the intro ends.
      #expect(abs(loop.beginTime - (introBegin + 4.2)) < 1e-6, "bar \(i): loop begins late")
      // Handoff: the intro's last value is the loop's first, on every track.
      for path in ["bounds.size.height", "position.x", "position.y"] {
        let last = Self.track(intro, path).last
        let first = Self.track(loop, path).first
        #expect(last != nil && last == first, "bar \(i) \(path): \(String(describing: last)) vs \(String(describing: first))")
      }
    }
    // The bars' own values stay the logo, so removing the animations shows the logo.
    #expect(view.upperBars.map(\.bounds.height) == Self.logoUpper)
    #expect(view.lowerBars.map(\.bounds.height) == Self.logoLower)
  }

  @Test("the same routine arms once; a new routine replaces both groups")
  func routineArmsOnce() {
    let view = RainbowLipsLayerView(size: 64)
    view.apply(motion: .routine(Self.polish), reduceMotion: false)
    view.apply(motion: .routine(Self.polish), reduceMotion: false)
    #expect(view.routineArmCount == 1)
    let other = RainbowLipsRoutine([(.talk, 3)])
    view.apply(motion: .routine(other), reduceMotion: false)
    #expect(view.routineArmCount == 2)
    let loop = Self.group(view.upperBars[0], RainbowLipsLayerView.movesLoopKey)
    // The talk loop is 3 s long; polish's was 4.2 s.
    #expect(abs((loop?.duration ?? 0) - 3) < 1e-6)
  }

  @Test("listening mid-routine glides from the pose on screen, not a snap to the logo")
  func voiceHandsOffFromTheRoutinePose() throws {
    let view = RainbowLipsLayerView(size: 64)
    var pursed = RainbowLipsMoves.Pose.logo
    pursed.heights = pursed.heights.map { $0 + 4 }
    pursed.centerX[0] += 2.86
    // The routine's on-screen pose, as the film writes it; then a routine; then live voice.
    view.apply(motion: .pose(pursed), reduceMotion: false)
    view.apply(motion: .routine(Self.polish), reduceMotion: false)
    for bar in view.upperBars + view.lowerBars { bar.removeAllAnimations() }
    // Off screen nothing plays, so the bars' own values stand in for the pose on screen.
    for (bar, (h, x)) in zip(view.upperBars, zip(pursed.heights, pursed.centerX)) {
      bar.bounds.size.height = h
      bar.position.x = x
    }
    view.apply(motion: .voice(.none), reduceMotion: false)
    let bar0 = view.upperBars[0]
    let position = try #require(
      bar0.animation(forKey: RainbowLipsLayerView.movesIntroKey) as? CABasicAnimation)
    let from = (position.fromValue as? NSValue)?.pointValue.x ?? 0
    #expect(abs(from - 9.11) < 1e-9, "glide starts at \(from), not the pose on screen")
    #expect((position.toValue as? NSValue)?.pointValue.x == 6.25, "glide ends off the logo")
    #expect(abs(position.duration - 0.12) < 1e-9)
    let height = Self.values(Self.keyframes(bar0, RainbowLipsLayerView.railKey))
    #expect(height.first == 5 + 4 && height.last == 5, "height glide: \(height)")
    // Entering voice from anything but a routine adds no glide.
    let fresh = RainbowLipsLayerView(size: 64)
    fresh.apply(motion: .voice(.none), reduceMotion: false)
    #expect(fresh.upperBars[0].animationKeys() == nil || fresh.upperBars[0].animationKeys() == [])
  }

  @Test("a new size with a new motion draws only the new motion")
  func resizeAppliesOnlyTheIncomingMotion() {
    let view = RainbowLipsLayerView(size: 64)
    view.apply(motion: .routine(Self.polish), reduceMotion: false)
    view.resize(to: 72)
    view.apply(motion: .softRail, reduceMotion: false)
    #expect(view.routineArmCount == 1, "the old routine was armed again at the new size")
    #expect(view.upperBars[0].animation(forKey: RainbowLipsLayerView.softKey) != nil)
    // The same motion at a new size re-arms at that size.
    view.resize(to: 80)
    view.apply(motion: .softRail, reduceMotion: false)
    #expect(view.upperBars[0].animation(forKey: RainbowLipsLayerView.softKey) != nil)
  }

  @Test("leaving a routine clears both of its groups")
  func leavingARoutineClearsIt() {
    let view = RainbowLipsLayerView(size: 64)
    view.apply(motion: .routine(Self.polish), reduceMotion: false)
    view.apply(motion: .softRail, reduceMotion: false)
    for bar in view.upperBars + view.lowerBars {
      #expect(bar.animation(forKey: RainbowLipsLayerView.movesIntroKey) == nil)
      #expect(bar.animation(forKey: RainbowLipsLayerView.movesLoopKey) == nil)
      #expect(bar.animation(forKey: RainbowLipsLayerView.softKey) != nil)
    }
  }

  @Test("a greeting plays once: an intro group and no loop, for one and five beats")
  func greetingIsAOneShot() throws {
    for beats in [1, 5] {
      let view = RainbowLipsLayerView(size: 64)
      let routine = try #require(SetupLipsState.languageGreeting(beats: beats).routine)
      view.apply(motion: .routine(routine), reduceMotion: false)
      for bar in view.upperBars + view.lowerBars {
        let intro = Self.group(bar, RainbowLipsLayerView.movesIntroKey)
        #expect(intro != nil && intro?.repeatCount == 0, "\(beats) beats: no single pass")
        #expect(intro?.fillMode == .forwards, "\(beats) beats: the pass does not hold its end")
        #expect(intro?.isRemovedOnCompletion == false, "\(beats) beats: the held end is dropped")
        #expect(bar.animation(forKey: RainbowLipsLayerView.movesLoopKey) == nil, "\(beats) beats looped")
      }
    }
  }

  @Test("under Reduce Motion a routine adds nothing and a film pose is the logo")
  func routinesHoldStillUnderReduceMotion() {
    let view = RainbowLipsLayerView(size: 64)
    view.apply(motion: .routine(Self.polish), reduceMotion: true)
    for layer in view.upperBars + view.lowerBars {
      #expect(layer.animationKeys() == nil || layer.animationKeys() == [])
    }
    var open = RainbowLipsMoves.Pose.logo
    open.heights = open.heights.map { $0 + 3 }
    view.apply(motion: .pose(open), reduceMotion: true)
    #expect(view.upperBars.map(\.bounds.height) == Self.logoUpper)
  }

  @Test("a film pose is written as the bars' own values, with no animation")
  func poseWritesModelValues() {
    let view = RainbowLipsLayerView(size: 64)
    var open = RainbowLipsMoves.Pose.logo
    open.heights = open.heights.map { $0 + 3 }
    open.centerX[0] += 2
    view.apply(motion: .pose(open), reduceMotion: false)
    #expect(view.upperBars.map(\.bounds.height) == Self.logoUpper.map { $0 + 3 })
    #expect(abs(view.upperBars[0].position.x - (6.25 + 2)) < 1e-9)
    for layer in view.upperBars + view.lowerBars {
      #expect(layer.animationKeys() == nil || layer.animationKeys() == [])
    }
    // Leaving the film puts the logo back.
    view.apply(motion: .softRail, reduceMotion: true)
    #expect(view.upperBars.map(\.bounds.height) == Self.logoUpper)
  }

  @Test("a routine that lost its loop gets it back when the view returns to a window")
  func routineReArmsInAWindow() {
    let view = RainbowLipsLayerView(size: 64)
    view.apply(motion: .routine(Self.polish), reduceMotion: false)
    for bar in view.upperBars + view.lowerBars { bar.removeAllAnimations() }
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 64, height: 64), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.contentView = view
    for bar in view.upperBars + view.lowerBars {
      #expect(bar.animation(forKey: RainbowLipsLayerView.movesLoopKey) != nil)
    }
  }

  /// #5456 premise P1: a picture of the hosted lips (the film tests' host and
  /// `cacheDisplay`) shows the bars' own values, so film poses can be compared in pixels.
  @Test("a captured picture shows the film pose the bars hold")
  func capturedPictureShowsThePose() throws {
    func picture(_ pose: RainbowLipsMoves.Pose) throws -> (png: Data, colored: Int) {
      let host = SetupFilmScreenTests.host(
        RainbowLipsMotionView(size: 64, motion: .pose(pose), reduceMotion: false)
          .frame(width: 64, height: 64), dark: false)
      let png = try SetupFilmScreenTests.png(host)
      let rep = try #require(NSBitmapImageRep(data: png))
      var colored = 0
      for y in 0..<rep.pixelsHigh {
        for x in 0..<rep.pixelsWide {
          guard let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.5 else { continue }
          // The bars are saturated; the empty host is clear or grey.
          if c.saturationComponent > 0.4 { colored += 1 }
        }
      }
      return (png, colored)
    }
    var open = RainbowLipsMoves.Pose.logo
    open.heights = open.heights.map { $0 + 6 }
    let logo = try picture(.logo)
    let wide = try picture(open)
    let logoAgain = try picture(.logo)
    print("P1 capture: logo \(logo.colored) colored pixels, open \(wide.colored)")
    #expect(logo.colored > 50, "the capture shows no bars")
    #expect(wide.colored > logo.colored, "a taller pose drew no more bar")
    #expect(logo.png != wide.png, "two poses drew the same picture")
    #expect(logo.png == logoAgain.png, "the same pose drew two pictures")
  }
}
