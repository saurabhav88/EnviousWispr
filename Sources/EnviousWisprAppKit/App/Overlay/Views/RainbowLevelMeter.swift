import AppKit
import EnviousWisprCore
import QuartzCore
import SwiftUI

// MARK: - RainbowLevelMeter

/// #2202: the level meter in the preview pill's header and the Level Rail.
///
/// **This `Canvas` draws the meter in pictures** (Settings tiles, the onboarding film,
/// anything with no voice reader). Live pills draw `RainbowLevelMeterMotionView` (#5373),
/// which reuses this type's history, fill and colour math on Core Animation so the bars
/// keep moving while the main thread is busy.
///
/// **Replaces the lips mark in THIS box only.** The mark stays everywhere else —
/// the menu bar, the polishing pill, settings. Founder direction, 2026-08-19: it
/// is a logo doing a meter's job, a square block of nine bars that has to be read
/// as a picture before it reads as movement, and it occupies the left edge the
/// timer should own. Bars on a baseline say "I can hear you" in a shape everyone
/// knows from every recorder ever made.
///
/// `barCount` history bars — 24 today — interpolate across the NINE brand spectrum
/// colours in order, red through violet, the same palette and the same order as
/// `RainbowLipsIcon`, so the two read as one family while the pill transitions
/// between layouts. An earlier version of this paragraph said "nine bars", which
/// confused the palette's size with the strip's; `colour(at:of:)` blends between
/// adjacent spectrum entries precisely so the two need not match.
///
/// **Symmetric about a centre line rather than growing off a floor.** That echoes
/// the mark it replaces, and it means the meter's visual weight does not shift
/// down the header as the level drops.
///
/// Fixed height in every state. This KEEPS a property rather than adding one: the
/// capsule is already height-neutral across modes, because `scaleEffect` does not
/// participate in layout (measured — `fittingSize` 95x44 at both 1.0 and 2.0).
/// The 2x mark overflows its own slot visually and nothing resizes. A meter
/// occupying one strip avoids reintroducing a real size change where the old
/// design only ever had an apparent one.
struct RainbowLevelMeter: View {
  /// Normalised audio level 0.0-1.0, polled every ~50 ms by the parent view. The
  /// same value `RainbowLipsIcon` reads, so this adds no timer and no new source.
  let audioLevel: Float

  /// The parent's poll counter, incremented once per sample whether or not the
  /// level changed.
  ///
  /// **The history cannot be driven by a change in `audioLevel`, and that is not a
  /// style preference — it is the difference between a waveform that drains and one
  /// that freezes.** `onChange` fires on a CHANGE, and silence is the one passage
  /// where consecutive samples are bit-identical, so a level-driven history stops
  /// scrolling exactly when the user stops talking: the shape of their last words
  /// sits frozen on screen until they speak again. Reading a strictly-increasing
  /// tick makes every poll a sample, so a pause scrolls out to the silence floor
  /// the way a record of volume should.
  let tick: Int

  var height: CGFloat = Metrics.standard.height
  var barWidth: CGFloat = Metrics.standard.barWidth
  var spacing: CGFloat = Metrics.standard.spacing

  /// Outcome observer for the rendered history update. Production uses the
  /// no-op default; host-view tests use it to prove the SwiftUI trigger feeds
  /// identical samples on successive poll ticks.
  var onHistoryChange: ([CGFloat]) -> Void = { _ in }

  /// #4841: draw every bar at the silence floor while the silent-mic notice
  /// shows. Display only: the history keeps recording, so the meter resumes with
  /// real audio the moment the notice clears.
  let isFlat: Bool

  /// #2216: the last `barCount` levels, oldest first. Bar `i` is a MOMENT, not a
  /// position on a shape.
  ///
  /// **The first version drew every bar from the same instant's level**, scaled by
  /// a fixed per-bar weight, so all nine could only rise and fall together — a
  /// level meter in a waveform's clothes. The founder caught it against the
  /// approved mockup, where each bar ran on its own CSS timer at its own phase and
  /// therefore only LOOKED like a record of anything. Real audio hands us one
  /// scalar per tick, so the only honest way to get that picture is to keep the
  /// scalars.
  @State private var history: [CGFloat]

  /// **A SEEDED METER IS A PICTURE AND STOPS ACCUMULATING (#2435).** Non-empty
  /// `initialHistory` is the caller declaring that it owns what this meter shows,
  /// so tick changes are ignored and the rendered bars are exactly what was
  /// handed in, on the first frame and every frame after it.
  ///
  /// **Two review rounds were spent trying to make an accumulating meter hold
  /// still, and both fixes only moved the artifact.** A FULL seed hit capacity on
  /// the first poll, dropped its oldest sample and shifted every bar. Seeding one
  /// SHORT moved it: `bars` right-aligns a short history and pads the old end,
  /// so the first frame carried a leading silence bar that the poll then pushed
  /// out — the same one-bar shift, arriving from the other side. The root was
  /// never the seed's length; it was that the meter kept accumulating into a
  /// picture somebody else had already decided.
  ///
  /// Production passes nothing, gets `[]`, and accumulates exactly as it always
  /// has — the branch cannot reach a live pill.
  private var isSeeded: Bool { !initialHistory.isEmpty }

  /// The history this meter was handed, if any. Held as well as seeded into
  /// `@State` because the seeded-ness is what decides whether ticks are read.
  private let initialHistory: [CGFloat]

  /// Seeds `history` so a meter that will never poll still shows a real shape
  /// (#2435).
  ///
  /// **Without it a still pill draws ONE sample and twenty-three bars at the
  /// silence floor**, because `history` starts empty and only `onChange(of: tick)`
  /// ever appends. The Appearance picker draws exactly that pill, and the Level
  /// Rail's entire identity is this meter, so the picker would misrepresent the
  /// design it is asking the user to choose.
  ///
  /// Seeded through an initializer rather than `onAppear`, which runs after the
  /// first layout and would show the flat meter for a frame before filling it —
  /// the same defect `initialPreview:` exists to avoid one view up.
  ///
  /// Production passes nothing and gets `[]`, which is exactly today's behaviour.
  init(
    audioLevel: Float,
    tick: Int,
    height: CGFloat = Metrics.standard.height,
    barWidth: CGFloat = Metrics.standard.barWidth,
    spacing: CGFloat = Metrics.standard.spacing,
    onHistoryChange: @escaping ([CGFloat]) -> Void = { _ in },
    initialHistory: [CGFloat] = [],
    isFlat: Bool = false
  ) {
    self.isFlat = isFlat
    self.audioLevel = audioLevel
    self.tick = tick
    self.height = height
    self.barWidth = barWidth
    self.spacing = spacing
    self.onHistoryChange = onHistoryChange
    self.initialHistory = initialHistory
    _history = State(initialValue: initialHistory)
  }

  /// About 1.2 seconds of history at the parent's 50 ms poll — long enough to read
  /// as a shape, short enough that it is recognisably what you just said.
  static let barCount = 24

  /// A bar's minimum share of the strip. Non-zero on purpose: a meter that
  /// collapses to nothing between words reads as "it stopped hearing me", which is
  /// the exact anxiety the preview exists to remove.
  static let silenceFraction: CGFloat = 0.14

  /// Additional share available at full level.
  static let peakFraction: CGFloat = 0.86

  /// The brand spectrum, sampled across the strip.
  ///
  /// **Positional, not per-sample.** The gradient stays still while heights scroll
  /// through it, which keeps the mark recognisable — colours crawling sideways
  /// would read as a progress bar rather than as our spectrum.
  static let spectrum: [Color] = [
    Color(red: 1.0, green: 0.165, blue: 0.251),  // #ff2a40 red
    Color(red: 1.0, green: 0.549, blue: 0.0),  // #ff8c00 orange
    Color(red: 1.0, green: 0.843, blue: 0.0),  // #ffd700 gold
    Color(red: 0.678, green: 1.0, blue: 0.184),  // #adff2f lime
    Color(red: 0.0, green: 0.98, blue: 0.604),  // #00fa9a spring
    Color(red: 0.0, green: 1.0, blue: 1.0),  // #00ffff cyan
    Color(red: 0.118, green: 0.565, blue: 1.0),  // #1e90ff blue
    Color(red: 0.255, green: 0.412, blue: 0.882),  // #4169e1 royal
    Color(red: 0.541, green: 0.169, blue: 0.886),  // #8a2be2 violet
  ]

  /// The colour at position `index` of `count`, interpolated across the spectrum so
  /// the gradient is smooth at any bar count.
  static func colour(at index: Int, of count: Int) -> Color {
    guard count > 1 else { return spectrum[0] }
    let t = CGFloat(min(max(index, 0), count - 1)) / CGFloat(count - 1)
    let scaled = t * CGFloat(spectrum.count - 1)
    let lower = Int(scaled)
    let upper = min(lower + 1, spectrum.count - 1)
    let frac = scaled - CGFloat(lower)
    return frac < 0.001
      ? spectrum[lower] : spectrum[lower].blended(with: spectrum[upper], amount: frac)
  }

  /// Fraction of the strip a sample occupies.
  ///
  /// Extracted so a test can assert it without rendering — a `Canvas` cannot be
  /// asked what it drew.
  static func fill(level: CGFloat) -> CGFloat {
    silenceFraction + peakFraction * min(max(level, 0), 1)
  }

  /// Push a sample onto the history, dropping the oldest once full.
  ///
  /// Pure and static so the scrolling behaviour is testable directly: this is the
  /// whole difference between a record and a level, and it is the part that was
  /// missing.
  static func pushed(_ history: [CGFloat], level: CGFloat, capacity: Int = barCount) -> [CGFloat] {
    guard capacity > 0 else { return [] }
    // Clamp on the way IN, so a bad sample cannot sit in the buffer for a second
    // and a bit poisoning every frame it appears in.
    var next = history + [min(max(level, 0), 1)]
    if next.count > capacity { next.removeFirst(next.count - capacity) }
    return next
  }

  /// The level to draw in each of `count` bars, right-aligned so the newest sample
  /// is always at the same edge — without this the whole waveform slides sideways
  /// for the first second of every recording.
  ///
  /// Extracted from the `Canvas` so it can be asserted directly: a `Canvas` cannot
  /// be asked what it drew, and this is the step that turns a buffer into bars.
  /// Every read is bounds-checked rather than trusting `history` to be the right
  /// length, because this runs on the heart path and an index slip here is a crash
  /// in the recording overlay.
  static func bars(history: [CGFloat], count: Int = barCount) -> [CGFloat] {
    guard count > 0 else { return [] }
    let pad = max(0, count - history.count)
    // A longer-than-expected buffer keeps its NEWEST samples, never its oldest.
    let offset = max(0, history.count - count)
    return (0..<count).map { i in
      let index = i - pad + offset
      return index >= 0 && index < history.count ? history[index] : 0
    }
  }

  var body: some View {
    Canvas { context, size in
      let levels = isFlat ? Array(repeating: 0, count: Self.barCount) : Self.bars(history: history)
      for i in 0..<Self.barCount {
        let barHeight = size.height * Self.fill(level: levels[i])
        let x = CGFloat(i) * (barWidth + spacing)
        let rect = CGRect(
          x: x, y: (size.height - barHeight) / 2,
          width: barWidth, height: barHeight)
        context.fill(
          Path(roundedRect: rect, cornerRadius: barWidth / 2),
          with: .color(Self.colour(at: i, of: Self.barCount)))
      }
    }
    .frame(width: Self.width(barWidth: barWidth, spacing: spacing), height: height)
    .onChange(of: tick) { _, _ in
      // A seeded meter is a PICTURE: the caller owns what it shows, so a poll
      // that exists only to synchronise scalars must not shift the bars.
      guard !isSeeded else { return }
      let next = Self.pushed(history, level: CGFloat(audioLevel))
      history = next
      onHistoryChange(next)
    }
    .accessibilityHidden(true)
  }

  /// Total width for `barCount` bars and their gaps. Derived rather than a
  /// literal, so the frame cannot drift from what the Canvas draws.
  static func width(barWidth: CGFloat, spacing: CGFloat) -> CGFloat {
    CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * spacing
  }
}

// MARK: - Metrics

extension RainbowLevelMeter {
  /// The two meter sizes the pills draw. One owner, so the picture (`Canvas`) and the
  /// live layers (`RainbowLevelMeterLayerView`) cannot drift apart.
  struct Metrics: Equatable {
    var height: CGFloat
    var barWidth: CGFloat
    var spacing: CGFloat

    /// The Reading Well header.
    static let standard = Metrics(height: 16, barWidth: 2, spacing: 1.5)
    /// The Level Rail: taller and wider-barred than the reading well's, so the rail rather
    /// than the clock is what the eye lands on.
    static let rail = Metrics(height: 24, barWidth: 3, spacing: 2)

    var width: CGFloat { RainbowLevelMeter.width(barWidth: barWidth, spacing: spacing) }
  }
}

// MARK: - RainbowLevelMeterMotionView

/// #5373: the live level meter on Core Animation, for the Level Rail and Reading Well.
///
/// **Not the `Canvas`, and the reason is a busy app.** A `Canvas` redraws on the main
/// thread, so while the main thread is blocked the bars stop wherever they were, often
/// high (measured 2026-12-13: 0 to 1 picture changes in a 1.5 s block, M5 Max and M1).
/// Here each poll hands the render server, for every bar, what that bar would show on
/// each later poll if no reading came: the levels to its right, then the floor. A poll
/// on time replaces that before its first step, so the screen is what the `Canvas`
/// drew. A blocked main thread lets it play, so the waveform keeps scrolling left one
/// slot per poll and drains to the floor, the way a pause in speech does. The bar
/// layers' own heights never leave the floor; motion lives only in animations.
///
/// Pictures (no voice reader) keep the `Canvas` (`RecordingOverlayView.levelMeter(_:)`).
struct RainbowLevelMeterMotionView: NSViewRepresentable {
  let level: Float
  let tick: Int
  let isFlat: Bool
  let metrics: RainbowLevelMeter.Metrics

  func makeNSView(context: Context) -> RainbowLevelMeterLayerView {
    RainbowLevelMeterLayerView(metrics: metrics, tick: tick, isFlat: isFlat)
  }

  func updateNSView(_ view: RainbowLevelMeterLayerView, context: Context) {
    view.resize(to: metrics)
    view.apply(level: level, tick: tick, isFlat: isFlat)
  }

  func sizeThatFits(
    _ proposal: ProposedViewSize, nsView: RainbowLevelMeterLayerView, context: Context
  ) -> CGSize? {
    CGSize(width: metrics.width, height: metrics.height)
  }

  static func dismantleNSView(_ view: RainbowLevelMeterLayerView, coordinator: ()) {
    #if DEBUG
      view.logPollTiming()
    #endif
  }
}

// MARK: - RainbowLevelMeterLayerView

/// `RainbowLevelMeter.barCount` plain bar layers, coloured and placed by the same
/// formulas as the `Canvas`.
final class RainbowLevelMeterLayerView: NSView {

  /// The animation key on every bar. Read by tests.
  static let drainKey = "drain"

  /// One step of the drain: the live poll interval, so a drain scrolls at the speed
  /// the polls do.
  static let stepSeconds = RecordingPollCadence.liveInterval

  /// How long the drain holds what is on screen before its first step. Two polls:
  /// saved Level Rail and Reading Well frames (2026-12-13) showed picture-change gaps
  /// of p50 50 ms, p90 60 to 67 ms, p99 100 to 159 ms (silent polls, which change
  /// nothing, inflate the tail), so an ordinary late poll still arrives before the
  /// drain moves.
  static let firstStepSeconds = 2 * stepSeconds

  private(set) var metrics: RainbowLevelMeter.Metrics
  /// Left to right. Read by tests.
  private(set) var bars: [CALayer] = []
  /// What the meter has shown, oldest first, kept by `RainbowLevelMeter.pushed`. Read
  /// by tests.
  private(set) var history: [CGFloat] = []
  /// How many times the bars reached the render server. Read by tests: a quiet poll at
  /// rest must not count.
  private(set) var commitCount = 0

  private var lastTick: Int
  private var isFlat: Bool
  /// When the drain now on the bars began, on `currentTime`'s clock. `nil` while the
  /// bars carry no drain, so a quiet poll at rest sends nothing.
  private var drainBegan: CFTimeInterval?
  private let currentTime: () -> CFTimeInterval

  init(
    metrics: RainbowLevelMeter.Metrics, tick: Int, isFlat: Bool = false,
    currentTime: @escaping () -> CFTimeInterval = { CACurrentMediaTime() }
  ) {
    self.metrics = metrics
    self.lastTick = tick
    self.isFlat = isFlat
    self.currentTime = currentTime
    super.init(frame: NSRect(x: 0, y: 0, width: metrics.width, height: metrics.height))
    wantsLayer = true
    buildBars()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  override var intrinsicContentSize: NSSize { NSSize(width: metrics.width, height: metrics.height) }

  /// Decorative: clicks pass through to the pill window.
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func isAccessibilityElement() -> Bool { false }

  /// One poll's reading. A new `tick` adds exactly one reading, the way the `Canvas`'s
  /// `onChange(of: tick)` did; the same tick again adds nothing. Mounting adds nothing.
  func apply(level: Float, tick: Int, isFlat: Bool) {
    let isNewTick = tick != lastTick
    guard isNewTick || isFlat != self.isFlat else { return }
    let now = currentTime()
    #if DEBUG
      if isNewTick { pollTiming.record(at: now, drainBegan: drainBegan) }
    #endif
    catchUp(to: now)
    self.isFlat = isFlat
    if isNewTick {
      lastTick = tick
      history = RainbowLevelMeter.pushed(history, level: CGFloat(level))
    }
    redraw(at: now)
  }

  func resize(to newMetrics: RainbowLevelMeter.Metrics) {
    guard newMetrics != metrics else { return }
    let now = currentTime()
    catchUp(to: now)
    metrics = newMetrics
    buildBars()
    invalidateIntrinsicContentSize()
    redraw(at: now)
  }

  // MARK: Drain

  /// How many drain steps were on screen `elapsed` seconds after a drain began: none
  /// during the first hold, then one per poll, at most `barCount`.
  static func stepsShown(elapsed: CFTimeInterval) -> Int {
    guard elapsed >= firstStepSeconds else { return 0 }
    let later = min(
      Double(RainbowLevelMeter.barCount),
      ((elapsed - firstStepSeconds) / stepSeconds).rounded(.down))
    return min(RainbowLevelMeter.barCount, 1 + Int(later))
  }

  /// What bar `bar` shows on each poll from now if no reading came: the levels at and
  /// right of it in order, ending at the last one above the floor. Empty when it would
  /// show only the floor.
  static func drainLevels(_ levels: [CGFloat], bar: Int) -> [CGFloat] {
    guard bar >= 0, bar < levels.count,
      let last = levels[bar...].lastIndex(where: { $0 > 0 })
    else { return [] }
    return Array(levels[bar...last])
  }

  /// Start times of `count` drain steps plus the end, in seconds: the first step holds
  /// `firstStepSeconds`, each later one `stepSeconds`. `count + 1` entries, as a
  /// discrete keyframe animation needs.
  static func drainTimes(count: Int) -> [CFTimeInterval] {
    guard count > 0 else { return [] }
    return [0] + (0..<count).map { firstStepSeconds + Double($0) * stepSeconds }
  }

  /// The history catches up with the screen: one floor reading per drain step already
  /// shown, so after a busy spell the meter goes on from what was on screen and never
  /// jumps back to what was there before it. Always followed by `redraw`, which starts
  /// the next drain or clears `drainBegan`.
  private func catchUp(to now: CFTimeInterval) {
    guard let began = drainBegan else { return }
    for _ in 0..<Self.stepsShown(elapsed: now - began) {
      history = RainbowLevelMeter.pushed(history, level: 0)
    }
  }

  private func redraw(at now: CFTimeInterval) {
    let levels =
      isFlat
      ? Array(repeating: CGFloat(0), count: RainbowLevelMeter.barCount)
      : RainbowLevelMeter.bars(history: history)
    let plans = bars.indices.map { Self.drainLevels(levels, bar: $0) }
    let isResting = plans.allSatisfy(\.isEmpty)
    if isResting && drainBegan == nil { return }

    let begin = layer?.convertTime(now, from: nil) ?? now
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for (bar, plan) in zip(bars, plans) {
      guard !plan.isEmpty else {
        bar.removeAnimation(forKey: Self.drainKey)
        continue
      }
      bar.add(drainAnimation(plan, beginTime: begin), forKey: Self.drainKey)
    }
    CATransaction.commit()
    drainBegan = isResting ? nil : now
    commitCount += 1
  }

  private func drainAnimation(_ plan: [CGFloat], beginTime: CFTimeInterval) -> CAKeyframeAnimation {
    let times = Self.drainTimes(count: plan.count)
    let duration = times.last ?? Self.firstStepSeconds
    let animation = CAKeyframeAnimation(keyPath: "bounds.size.height")
    animation.calculationMode = .discrete
    animation.values = plan.map { RainbowLevelMeter.fill(level: $0) * metrics.height }
    animation.keyTimes = times.map { NSNumber(value: $0 / duration) }
    animation.duration = duration
    animation.beginTime = beginTime
    return animation
  }

  // MARK: Layers

  private var floorHeight: CGFloat { RainbowLevelMeter.fill(level: 0) * metrics.height }

  #if DEBUG
    /// Debug builds only (#5373): how the polls reached this meter, written to `app.log`
    /// when the pill goes away, so a run can check `firstStepSeconds` against real polls.
    private var pollTiming = PollTiming()

    struct PollTiming {
      private(set) var ticks = 0
      /// Polls that found the drain already stepped: later than `firstStepSeconds`.
      private(set) var late = 0
      /// Seconds between delivered polls.
      private(set) var gaps: [CFTimeInterval] = []
      private var lastTickAt: CFTimeInterval?

      mutating func record(at now: CFTimeInterval, drainBegan: CFTimeInterval?) {
        ticks += 1
        if let lastTickAt { gaps.append(now - lastTickAt) }
        lastTickAt = now
        if let drainBegan, RainbowLevelMeterLayerView.stepsShown(elapsed: now - drainBegan) > 0 {
          late += 1
        }
      }
    }

    func logPollTiming() {
      let timing = pollTiming
      let gaps = timing.gaps.sorted()
      func gapMS(_ percentile: Double) -> String {
        guard !gaps.isEmpty else { return "n/a" }
        let rank = max(1, Int((Double(gaps.count) * percentile).rounded(.up)))
        return String(Int((gaps[rank - 1] * 1000).rounded()))
      }
      let line =
        "level meter polls: ticks=\(timing.ticks) late=\(timing.late) "
        + "p50_gap_ms=\(gapMS(0.5)) p90_gap_ms=\(gapMS(0.9)) longest_gap_ms=\(gapMS(1))"
      Task { await AppLogger.shared.log(line, level: .info, category: "Overlay") }
    }
  #endif

  private func buildBars() {
    guard let root = layer else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for bar in bars { bar.removeFromSuperlayer() }
    frame.size = NSSize(width: metrics.width, height: metrics.height)
    bars = (0..<RainbowLevelMeter.barCount).map { i in
      let bar = CALayer()
      bar.backgroundColor =
        NSColor(RainbowLevelMeter.colour(at: i, of: RainbowLevelMeter.barCount)).cgColor
      bar.cornerRadius = metrics.barWidth / 2
      bar.bounds = CGRect(x: 0, y: 0, width: metrics.barWidth, height: floorHeight)
      bar.position = CGPoint(
        x: CGFloat(i) * (metrics.barWidth + metrics.spacing) + metrics.barWidth / 2,
        y: metrics.height / 2)
      root.addSublayer(bar)
      return bar
    }
    CATransaction.commit()
    // Rebuilt bars carry no drain; the next `redraw` sends the current one.
    drainBegan = nil
  }
}

extension Color {
  /// Linear blend towards another colour, for the meter's positional gradient.
  fileprivate func blended(with other: Color, amount: CGFloat) -> Color {
    let a = NSColor(self).usingColorSpace(.sRGB) ?? .white
    let b = NSColor(other).usingColorSpace(.sRGB) ?? .white
    let t = min(max(amount, 0), 1)
    return Color(
      red: a.redComponent + (b.redComponent - a.redComponent) * t,
      green: a.greenComponent + (b.greenComponent - a.greenComponent) * t,
      blue: a.blueComponent + (b.blueComponent - a.blueComponent) * t)
  }
}
