import AppKit
import EnviousWisprCore
import QuartzCore
import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// #5373: the Level Rail and Reading Well meters on Core Animation.
///
/// **Product Outcome.** When these fail, the user sees the live meter stop high while the
/// app is busy, jump back to old words after a busy spell, keep a loud bar it already
/// scrolled past, or move while the silent-mic notice shows.
///
/// **Reads committed animations, not pixels**, as `RainbowLipsRailTests` does: Core
/// Animation's presentation frames are not reachable from an off-screen render. Expected
/// numbers are written out by hand from plan §3.2 (a step is 0.05 s, the first step holds
/// 0.1 s, the floor is 0.14 of the strip), never computed with the code under test.
@MainActor
@Suite(.tags(.productOutcome))
struct RainbowLevelMeterMotionTests {

  init() { _ = NSApplication.shared }

  // MARK: - Helpers

  /// A clock the test moves by hand.
  private final class Clock {
    var now: CFTimeInterval = 100
  }

  /// The Level Rail meter (24 pt tall, 3 pt bars, 2 pt gaps) on a hand-moved clock.
  private static func meter(
    _ clock: Clock, tick: Int = 0, metrics: RainbowLevelMeter.Metrics = .rail
  ) -> RainbowLevelMeterLayerView {
    RainbowLevelMeterLayerView(metrics: metrics, tick: tick, currentTime: { clock.now })
  }

  private static func drain(_ bar: CALayer) -> CAKeyframeAnimation? {
    bar.animation(forKey: RainbowLevelMeterLayerView.drainKey) as? CAKeyframeAnimation
  }

  private static func values(_ animation: CAKeyframeAnimation?) -> [CGFloat] {
    (animation?.values ?? []).compactMap { ($0 as? NSNumber).map { CGFloat($0.doubleValue) } }
  }

  private static func keyTimes(_ animation: CAKeyframeAnimation?) -> [Double] {
    (animation?.keyTimes ?? []).map(\.doubleValue)
  }

  private static func close(_ a: [Double], _ b: [Double]) -> Bool {
    a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) < 0.0001 }
  }

  private static func close(_ a: [CGFloat], _ b: [CGFloat]) -> Bool {
    a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) < 0.0001 }
  }

  // MARK: - 1. What each bar plays if no reading comes

  /// History [1.0, 0.5] on the 24 pt rail: bars 22 and 23 hold them, the rest the floor.
  /// Heights: floor 0.14 x 24 = 3.36, full 24, half (0.14 + 0.43) x 24 = 13.68.
  @Test("each bar plays the readings to its right one poll at a time, then the floor")
  func drainPlaysTheReadingsToTheRight() throws {
    let clock = Clock()
    let view = Self.meter(clock)
    view.apply(level: 1, tick: 1, isFlat: false)
    view.apply(level: 0.5, tick: 2, isFlat: false)

    let last = try #require(Self.drain(view.bars[23]))
    #expect(last.calculationMode == .discrete)
    #expect(Self.close(Self.values(last), [13.68]))
    #expect(Self.close(Self.keyTimes(last), [0, 1]))
    #expect(abs(last.duration - 0.1) < 0.0001, "the newest reading holds one first step")

    let loud = try #require(Self.drain(view.bars[22]))
    #expect(Self.close(Self.values(loud), [24, 13.68]))
    #expect(Self.close(Self.keyTimes(loud), [0, 0.1 / 0.15, 1]))
    #expect(abs(loud.duration - 0.15) < 0.0001)

    let left = try #require(Self.drain(view.bars[0]))
    #expect(
      Self.close(
        Self.values(left), Array(repeating: CGFloat(3.36), count: 22) + [24, 13.68]))
    #expect(abs(left.duration - 1.25) < 0.0001, "0.1 s, then 23 steps of 0.05 s")
    for bar in view.bars {
      #expect(abs(bar.bounds.height - 3.36) < 0.0001, "a bar's own height left the floor")
    }
  }

  // MARK: - 2. The history follows the screen

  @Test(
    "steps shown: none in the first hold, then one per poll, at most one per bar",
    arguments: [(0.099, 0), (0.101, 1), (0.149, 1), (0.151, 2), (0.301, 5), (5.0, 24)])
  func stepsShown(elapsed: Double, expected: Int) {
    #expect(RainbowLevelMeterLayerView.stepsShown(elapsed: elapsed) == expected)
  }

  @Test("a poll on time adds no floor; a late poll adds one floor per step the screen showed")
  func latePollsCatchTheHistoryUp() {
    let clock = Clock()
    let view = Self.meter(clock)
    // Levels a Float holds exactly, so the history compares exactly.
    view.apply(level: 0.875, tick: 1, isFlat: false)
    clock.now += 0.06
    view.apply(level: 0.75, tick: 2, isFlat: false)
    #expect(view.history == [0.875, 0.75], "a poll 60 ms later added a floor")
    clock.now += 0.14
    view.apply(level: 0.625, tick: 3, isFlat: false)
    #expect(view.history == [0.875, 0.75, 0, 0.625], "a poll 140 ms later did not add one floor")
    clock.now += 4.8
    view.apply(level: 0.5, tick: 4, isFlat: false)
    #expect(
      view.history == Array(repeating: CGFloat(0), count: 23) + [0.5],
      "after a 4.8 s block the meter went back to the words before it")
  }

  // MARK: - 3. What reaches the render server

  @Test("a loud poll then a quiet poll clears the rightmost bar and moves the loud one left")
  func aQuietSlotDropsItsLoudAnimation() throws {
    let clock = Clock()
    let view = Self.meter(clock)
    view.apply(level: 1, tick: 1, isFlat: false)
    #expect(Self.drain(view.bars[23]) != nil)
    clock.now += 0.05
    view.apply(level: 0, tick: 2, isFlat: false)
    #expect(Self.drain(view.bars[23]) == nil, "the rightmost bar kept the loud reading")
    let moved = try #require(Self.drain(view.bars[22]))
    #expect(Self.close(Self.values(moved), [24]))
  }

  @Test("quiet polls at rest send nothing, and a drained meter carries no animation")
  func quietPollsAtRestSendNothing() {
    let clock = Clock()
    let view = Self.meter(clock)
    for tick in 1...5 {
      view.apply(level: 0, tick: tick, isFlat: false)
      clock.now += 0.05
    }
    #expect(view.commitCount == 0, "quiet polls on a resting meter reached the render server")

    view.apply(level: 1, tick: 6, isFlat: false)
    for tick in 7...30 {
      clock.now += 0.05
      view.apply(level: 0, tick: tick, isFlat: false)
    }
    // 1 loud poll, 23 polls while the loud reading crosses, 1 that clears the last bar.
    #expect(view.commitCount == 25)
    #expect(view.bars.allSatisfy { Self.drain($0) == nil })
    for tick in 31...35 {
      clock.now += 0.05
      view.apply(level: 0, tick: tick, isFlat: false)
    }
    #expect(view.commitCount == 25, "quiet polls after the drain still reached the render server")
  }

  @Test("the same poll twice adds one reading, and mounting adds none")
  func onePushPerTick() {
    let clock = Clock()
    let view = Self.meter(clock, tick: 7)
    view.apply(level: 0.5, tick: 7, isFlat: false)
    #expect(view.history.isEmpty, "mounting invented a reading")
    view.apply(level: 0.5, tick: 8, isFlat: false)
    view.apply(level: 0.5, tick: 8, isFlat: false)
    #expect(view.history == [0.5])
  }

  // MARK: - 4. The silent-mic notice

  @Test("the silent-mic notice flattens at once, keeps recording, and lifts at once")
  func flatEntryAndExitAtTheSameTick() throws {
    let clock = Clock()
    let view = Self.meter(clock)
    view.apply(level: 1, tick: 1, isFlat: false)
    view.apply(level: 1, tick: 1, isFlat: true)
    #expect(view.bars.allSatisfy { Self.drain($0) == nil }, "the notice left a bar moving")
    #expect(view.history == [1], "entering the notice added a reading")

    clock.now += 0.5
    view.apply(level: 0.375, tick: 2, isFlat: true)
    #expect(view.history == [1, 0.375], "while flat a poll padded or dropped its reading")
    #expect(view.bars.allSatisfy { Self.drain($0) == nil })

    view.apply(level: 0.375, tick: 2, isFlat: false)
    #expect(view.history == [1, 0.375], "leaving the notice added a reading")
    // Heights: (0.14 + 0.86 x 0.375) x 24 = 11.1.
    #expect(Self.close(Self.values(Self.drain(view.bars[23])), [11.1]))
    #expect(Self.close(Self.values(Self.drain(view.bars[22])), [24, 11.1]))
  }

  // MARK: - 5. Bars

  @Test("24 bars at the floor, placed and coloured like the picture meter, rebuilt on resize")
  func barsMatchThePictureMeter() throws {
    let clock = Clock()
    let view = Self.meter(clock)
    try #require(view.bars.count == 24)
    // Rail: bar i centred at i x (3 + 2) + 1.5, floor 0.14 x 24, middle of 24.
    for (i, bar) in view.bars.enumerated() {
      #expect(abs(bar.position.x - (CGFloat(i) * 5 + 1.5)) < 0.0001)
      #expect(abs(bar.position.y - 12) < 0.0001)
      #expect(abs(bar.bounds.width - 3) < 0.0001)
      #expect(abs(bar.bounds.height - 3.36) < 0.0001)
      #expect(abs(bar.cornerRadius - 1.5) < 0.0001)
    }
    let redFill = try #require(view.bars[0].backgroundColor)
    let violetFill = try #require(view.bars[23].backgroundColor)
    let red = try #require(NSColor(cgColor: redFill)?.usingColorSpace(.sRGB))
    let violet = try #require(NSColor(cgColor: violetFill)?.usingColorSpace(.sRGB))
    // #ff2a40 and #8a2be2, the spectrum's ends.
    #expect(abs(red.redComponent - 1) < 0.01 && abs(red.blueComponent - 0.251) < 0.01)
    #expect(abs(violet.redComponent - 0.541) < 0.01 && abs(violet.blueComponent - 0.886) < 0.01)

    view.apply(level: 1, tick: 1, isFlat: false)
    view.resize(to: .standard)
    // Reading Well: bar i centred at i x 3.5 + 1, floor 0.14 x 16 = 2.24.
    #expect(abs(view.bars[23].position.x - 81.5) < 0.0001)
    #expect(abs(view.bars[0].bounds.height - 2.24) < 0.0001)
    #expect(Self.close(Self.values(Self.drain(view.bars[23])), [16]), "resize dropped the drain")
  }

  // MARK: - 6. Live pills use it, pictures do not

  private static func layerMeters(in view: NSView) -> Int {
    (view is RainbowLevelMeterLayerView ? 1 : 0)
      + view.subviews.reduce(0) { $0 + layerMeters(in: $1) }
  }

  private static func hostedMeters(
    _ design: RecordingPillDesign, levelSampleProvider: (() -> AudioLevelSample)?
  ) -> Int {
    let view = RecordingOverlayView(
      levelSampleProvider: levelSampleProvider,
      livePreviewProvider: { .off },
      onContentHeightChange: { _ in },
      chrome: design.chrome,
      position: .top,
      isLocked: false,
      notice: nil,
      cadence: .still)
    let host = NSHostingView(rootView: view.frame(width: design.width))
    let frame = NSRect(x: 0, y: 0, width: design.width, height: 200)
    let window = NSWindow(
      contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.frame = frame
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    return layerMeters(in: host)
  }

  @Test(
    "a live Level Rail or Reading Well draws the layer meter; a picture keeps the drawn one",
    arguments: [RecordingPillDesign.levelRail, .readingWell])
  func liveAndPictureMeters(design: RecordingPillDesign) {
    #expect(
      Self.hostedMeters(
        design, levelSampleProvider: { AudioLevelSample(level: 0.4, capturedAt: 1) })
        == 1)
    #expect(Self.hostedMeters(design, levelSampleProvider: nil) == 0)
  }
}
