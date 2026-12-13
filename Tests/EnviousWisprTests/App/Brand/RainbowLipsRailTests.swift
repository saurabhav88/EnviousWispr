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
}
