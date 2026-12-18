import AppKit
import EnviousWisprCore
import QuartzCore
import SwiftUI

// MARK: - RainbowLipsMotionView

/// The rainbow lips in motion (#5354): the recording pill's voice (the Rail),
/// the waiting screens' gentle wave (the soft rail), and the Setup window's
/// move routines and film poses (#5456, `RainbowLipsMoves`).
///
/// **Core Animation, not a SwiftUI redraw, and the reason is a busy app.** A
/// `Canvas` or `TimelineView` redraws on the main thread, so while the main
/// thread is blocked the lips freeze wherever they were, often wide open
/// (#4979, #5051, #4604). Here every reading is handed to the render server as
/// one short animation that ends at the logo, so the lips keep settling to rest
/// however busy the app is. The bar layers' own values never leave the logo;
/// motion lives only in animations.
///
/// Still forms (a picture, the grey silent mic, the red alert) stay on
/// `RainbowLipsIcon`.
struct RainbowLipsMotionView: NSViewRepresentable {

  enum Motion: Equatable, Sendable {
    /// The recording pill: the newest voice reading.
    case voice(AudioLevelSample)
    /// A waiting screen: the slow wave on a fixed timer. Decorative.
    case softRail
    /// #5456: a Setup page's move routine, baked once and played by the render
    /// server, so a busy main thread cannot freeze it. Decorative.
    case routine(RainbowLipsRoutine)
    /// #5456: the tour film's lips at one film moment. Written as the layers'
    /// own values with no animation, so the film's Pause holds them.
    case pose(RainbowLipsMoves.Pose)
  }

  let size: CGFloat
  let motion: Motion
  let reduceMotion: Bool

  func makeNSView(context: Context) -> RainbowLipsLayerView {
    let view = RainbowLipsLayerView(size: size)
    view.apply(motion: motion, reduceMotion: reduceMotion)
    return view
  }

  func updateNSView(_ view: RainbowLipsLayerView, context: Context) {
    view.resize(to: size)
    view.apply(motion: motion, reduceMotion: reduceMotion)
  }

  func sizeThatFits(
    _ proposal: ProposedViewSize, nsView: RainbowLipsLayerView, context: Context
  ) -> CGSize? {
    CGSize(width: size, height: size)
  }
}

// MARK: - RainbowLipsLayerView

/// Eighteen plain bar layers in two lip layers, built from `RainbowLipsGeometry`.
final class RainbowLipsLayerView: NSView {

  /// What the view is doing now. A change of mode removes the old animations
  /// first, so two motions never mix.
  enum Mode: Equatable {
    case none
    case voice(reduceMotion: Bool)
    case softRail(reduceMotion: Bool)
    case routine(RainbowLipsRoutine, reduceMotion: Bool)
    case pose(reduceMotion: Bool)
  }

  private(set) var size: CGFloat
  private(set) var mode: Mode = .none
  /// Upper bars left to right, then the lower bars. Read by tests.
  private(set) var upperBars: [CALayer] = []
  private(set) var lowerBars: [CALayer] = []
  let upperLip = CALayer()
  let lowerLip = CALayer()
  /// How many times a reading reached the render server. Read by tests: a
  /// reading that changes nothing must not count.
  private(set) var commitCount = 0

  /// Fresh readings, oldest first. A reading is fresh only when its capture
  /// time is later than the newest one here; `.none` (time 0) never is.
  private var history: [AudioLevelSample] = []
  /// True when the last thing sent was a glide back to the logo, so a quiet
  /// reading has nothing to send.
  private var restingCommitted = true

  /// Animation keys, one per motion. Read by tests.
  static let railKey = "rail"
  static let glowKey = "glow"
  static let softKey = "soft"
  /// #5456: a routine's first pass from the pose on screen, then its loop.
  /// Two keys because a layer keeps one animation per key, and each group
  /// carries all three tracks (height, x, y) of one bar.
  static let movesIntroKey = "movesIntro"
  static let movesLoopKey = "movesLoop"

  /// How many times a routine was armed. Read by tests.
  private(set) var routineArmCount = 0
  /// Baked loops, one per routine: a page shown again costs no new bake.
  private static var bakedLoops: [RainbowLipsRoutine: RainbowLipsMoves.Track] = [:]

  private var scale: CGFloat { size / RainbowLipsGeometry.canvas }

  init(size: CGFloat) {
    self.size = size
    super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
    wantsLayer = true
    buildLayers()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  override var intrinsicContentSize: NSSize { NSSize(width: size, height: size) }

  /// Decorative: clicks and drags pass through to the pill window.
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func isAccessibilityElement() -> Bool { false }

  /// A repeating soft rail or routine loop is re-added if the view comes back
  /// to a window without it, so a waiting screen shown twice still moves.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard window != nil else {
      // #5456: a routine off screen keeps no animations; it re-arms on return (below).
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      for barLayer in allBars {
        barLayer.removeAnimation(forKey: Self.movesIntroKey)
        barLayer.removeAnimation(forKey: Self.movesLoopKey)
      }
      CATransaction.commit()
      return
    }
    switch mode {
    case .softRail(reduceMotion: false)
    where upperBars.first?.animation(forKey: Self.softKey) == nil:
      startSoftRail()
    case .routine(let routine, reduceMotion: false)
    where !routine.playsOnce && upperBars.first?.animation(forKey: Self.movesLoopKey) == nil:
      startRoutine(routine, from: presentationPose())
    default:
      break
    }
  }

  func resize(to newSize: CGFloat) {
    guard newSize != size else { return }
    size = newSize
    mode = .none
    buildLayers()
    invalidateIntrinsicContentSize()
    // Rebuilt layers carry no animation and no mode. `updateNSView` applies the incoming
    // motion right after this, so it alone decides what is drawn at the new size (#5456: a
    // size and mode change together never re-arms the old motion first).
  }

  func apply(motion: RainbowLipsMotionView.Motion, reduceMotion: Bool) {
    switch motion {
    case .voice(let sample):
      enter(.voice(reduceMotion: reduceMotion))
      feed(sample)
    case .softRail:
      enter(.softRail(reduceMotion: reduceMotion))
    case .routine(let routine):
      enter(.routine(routine, reduceMotion: reduceMotion))
    case .pose(let pose):
      enter(.pose(reduceMotion: reduceMotion))
      write(reduceMotion ? .logo : pose)
    }
  }

  // MARK: Layers

  private func buildLayers() {
    guard let root = layer else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    upperLip.removeFromSuperlayer()
    lowerLip.removeFromSuperlayer()
    upperLip.sublayers = nil
    lowerLip.sublayers = nil
    upperBars = []
    lowerBars = []
    frame.size = NSSize(width: size, height: size)
    for lip in [upperLip, lowerLip] {
      lip.frame = CGRect(x: 0, y: 0, width: size, height: size)
      root.addSublayer(lip)
    }
    // Layer y grows UP; the table's y grows down. An upper bar is pinned at its
    // bottom edge and grows up; a lower bar is pinned at its top edge and grows
    // down, so the lips open away from the middle.
    for (bars, lip, isUpper) in [
      (RainbowLipsGeometry.upper, upperLip, true), (RainbowLipsGeometry.lower, lowerLip, false),
    ] {
      for bar in bars {
        let barLayer = CALayer()
        barLayer.backgroundColor = bar.cgColor
        barLayer.cornerRadius = RainbowLipsGeometry.cornerRadius * scale
        barLayer.anchorPoint = CGPoint(x: 0.5, y: isUpper ? 0 : 1)
        barLayer.bounds = CGRect(
          x: 0, y: 0, width: RainbowLipsGeometry.barWidth * scale, height: bar.h * scale)
        barLayer.position = CGPoint(
          x: (bar.x + RainbowLipsGeometry.barWidth / 2) * scale,
          y: size - (isUpper ? bar.y + bar.h : bar.y) * scale)
        lip.addSublayer(barLayer)
        if isUpper { upperBars.append(barLayer) } else { lowerBars.append(barLayer) }
      }
    }
    CATransaction.commit()
  }

  private var allBars: [CALayer] { upperBars + lowerBars }

  /// Each bar's logo height in points, upper bars then lower bars.
  private var restHeights: [CGFloat] {
    (RainbowLipsGeometry.upper + RainbowLipsGeometry.lower).map { $0.h * scale }
  }

  // MARK: Modes

  private func enter(_ newMode: Mode) {
    guard newMode != mode else { return }
    // Read before the old animations go, so a new routine starts where the eye is.
    let onScreen = presentationPose()
    let oldMode = mode
    let leavingPose: Bool
    if case .pose = oldMode { leavingPose = true } else { leavingPose = false }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for barLayer in allBars {
      barLayer.removeAnimation(forKey: Self.railKey)
      barLayer.removeAnimation(forKey: Self.glowKey)
      barLayer.removeAnimation(forKey: Self.softKey)
      barLayer.removeAnimation(forKey: Self.movesIntroKey)
      barLayer.removeAnimation(forKey: Self.movesLoopKey)
      barLayer.shadowOpacity = 0
      barLayer.shadowPath = nil
    }
    upperLip.removeAnimation(forKey: Self.railKey)
    lowerLip.removeAnimation(forKey: Self.railKey)
    CATransaction.commit()
    // Every other mode keeps the logo as the layers' own values.
    if leavingPose { write(.logo) }
    history = []
    restingCommitted = true
    mode = newMode

    switch newMode {
    case .none, .softRail(reduceMotion: true), .routine(_, reduceMotion: true), .pose:
      break
    case .voice(reduceMotion: false):
      // #5456: Practice starts listening mid-routine. Glide from the pose on screen rather
      // than snapping to the logo; the first live reading takes over through the rail key.
      if case .routine(_, reduceMotion: false) = oldMode { handOffToVoice(from: onScreen) }
    case .voice(reduceMotion: true):
      prepareGlow()
    case .softRail(reduceMotion: false):
      startSoftRail()
    case .routine(let routine, reduceMotion: false):
      startRoutine(routine, from: onScreen)
    }
  }

  // MARK: Routines and poses (#5456)

  /// Where the bars are on screen now, in logo units, including any lip offset
  /// the voice Rail is playing.
  private func presentationPose() -> RainbowLipsMoves.Pose {
    guard scale > 0, upperBars.count == 9, lowerBars.count == 9 else { return .logo }
    func lipOffset(_ lip: CALayer) -> CGFloat {
      (lip.presentation()?.position.y ?? lip.position.y) - lip.position.y
    }
    var pose = RainbowLipsMoves.Pose.logo
    for (i, barLayer) in allBars.enumerated() {
      let shown = barLayer.presentation() ?? barLayer
      let lift = lipOffset(i < 9 ? upperLip : lowerLip)
      pose.heights[i] = shown.bounds.height / scale
      pose.centerX[i] = shown.position.x / scale
      pose.anchorY[i] = (size - shown.position.y - lift) / scale
    }
    return pose
  }

  /// Writes a pose as the layers' own values, with no animation.
  private func write(_ pose: RainbowLipsMoves.Pose) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for (i, barLayer) in allBars.enumerated() where i < pose.heights.count {
      barLayer.bounds.size.height = pose.heights[i] * scale
      barLayer.position = CGPoint(x: pose.centerX[i] * scale, y: size - pose.anchorY[i] * scale)
    }
    CATransaction.commit()
  }

  /// How long the glide from a routine's pose into the live voice takes.
  static let voiceHandoffSeconds: TimeInterval = 0.12

  /// Each bar glides from where the routine left it to its logo place and height.
  private func handOffToVoice(from onScreen: RainbowLipsMoves.Pose) {
    let logo = RainbowLipsMoves.Pose.logo
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for (i, barLayer) in allBars.enumerated() {
      let position = CABasicAnimation(keyPath: "position")
      position.fromValue = NSValue(
        point: NSPoint(x: onScreen.centerX[i] * scale, y: size - onScreen.anchorY[i] * scale))
      position.toValue = NSValue(
        point: NSPoint(x: logo.centerX[i] * scale, y: size - logo.anchorY[i] * scale))
      position.duration = Self.voiceHandoffSeconds
      barLayer.add(position, forKey: Self.movesIntroKey)
      let height = logo.heights[i] * scale
      barLayer.add(
        Self.readingAnimation(
          keyPath: "bounds.size.height", from: onScreen.heights[i] * scale, to: height,
          rest: height),
        forKey: Self.railKey)
    }
    CATransaction.commit()
  }

  /// One pass from the pose on screen, then (unless the routine plays once) the
  /// baked loop, starting exactly when the pass ends. The pass's last frame is
  /// the loop's first, so the handoff has no seam.
  private func startRoutine(_ routine: RainbowLipsRoutine, from start: RainbowLipsMoves.Pose) {
    var loop: RainbowLipsMoves.Track?
    if !routine.playsOnce {
      let baked = Self.bakedLoops[routine] ?? RainbowLipsMoves.loop(routine)
      Self.bakedLoops[routine] = baked
      loop = baked
    }
    let intro = RainbowLipsMoves.intro(routine, from: start, loop: loop)
    let begin = upperLip.convertTime(CACurrentMediaTime(), from: nil)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for (i, barLayer) in allBars.enumerated() {
      let first = group(intro, bar: i)
      first.beginTime = begin
      if routine.playsOnce {
        // A one-shot holds its last frame until the state changes.
        first.fillMode = .forwards
      } else {
        // The loop starts exactly when the pass ends, so the pass removes itself.
        first.isRemovedOnCompletion = true
      }
      barLayer.add(first, forKey: Self.movesIntroKey)
      if let loop {
        let repeating = group(loop, bar: i)
        repeating.beginTime = begin + intro.duration
        repeating.repeatCount = .infinity
        barLayer.add(repeating, forKey: Self.movesLoopKey)
      }
    }
    CATransaction.commit()
    routineArmCount += 1
  }

  /// One bar's height, x and y tracks in points, as one group.
  private func group(_ track: RainbowLipsMoves.Track, bar i: Int) -> CAAnimationGroup {
    let count = track.frames.count
    let keyTimes = (0..<count).map { NSNumber(value: Double($0) / Double(max(count - 1, 1))) }
    func keyframes(_ keyPath: String, _ value: (RainbowLipsMoves.Pose) -> CGFloat)
      -> CAKeyframeAnimation
    {
      let animation = CAKeyframeAnimation(keyPath: keyPath)
      animation.values = track.frames.map(value)
      animation.keyTimes = keyTimes
      animation.calculationMode = .linear
      animation.duration = track.duration
      return animation
    }
    let group = CAAnimationGroup()
    group.animations = [
      keyframes("bounds.size.height") { $0.heights[i] * self.scale },
      keyframes("position.x") { $0.centerX[i] * self.scale },
      keyframes("position.y") { self.size - $0.anchorY[i] * self.scale },
    ]
    group.duration = track.duration
    group.isRemovedOnCompletion = false
    return group
  }

  /// Reduce Motion: each bar gets a soft glow in its own colour, off at rest.
  /// `shadowPath` is set so the glow costs a shape, not a scan of the layer.
  private func prepareGlow() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for (barLayer, bar) in zip(allBars, RainbowLipsGeometry.upper + RainbowLipsGeometry.lower) {
      barLayer.shadowColor = bar.cgColor
      barLayer.shadowRadius = RainbowLipsGeometry.glowRadius * scale
      barLayer.shadowOffset = .zero
      barLayer.shadowOpacity = 0
      barLayer.shadowPath = CGPath(
        roundedRect: barLayer.bounds,
        cornerWidth: barLayer.cornerRadius, cornerHeight: barLayer.cornerRadius, transform: nil)
    }
    CATransaction.commit()
  }

  /// One repeating animation per bar, all started together: each bar's delay
  /// is inside `RainbowLipsGeometry.softGain`, so it is applied exactly once.
  private func startSoftRail() {
    let samples = RainbowLipsGeometry.softSamples
    let period = RainbowLipsGeometry.softPeriod
    let keyTimes = (0..<samples).map { NSNumber(value: Double($0) / Double(samples - 1)) }
    let begin = upperLip.convertTime(CACurrentMediaTime(), from: nil)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for (isLower, bars) in [(false, upperBars), (true, lowerBars)] {
      for (i, barLayer) in bars.enumerated() {
        let animation = CAKeyframeAnimation(keyPath: "bounds.size.height")
        animation.values = (0..<samples).map { k in
          let t = period * Double(k) / Double(samples - 1)
          return RainbowLipsGeometry.softHeight(bar: i, lower: isLower, t: t) * scale
        }
        animation.keyTimes = keyTimes
        animation.duration = period
        animation.repeatCount = .infinity
        animation.timeOffset = 0
        animation.beginTime = begin
        animation.isRemovedOnCompletion = false
        barLayer.add(animation, forKey: Self.softKey)
      }
    }
    CATransaction.commit()
  }

  // MARK: Voice

  private func feed(_ sample: AudioLevelSample) {
    guard sample.capturedAt > (history.last?.capturedAt ?? 0) else { return }
    if let last = history.last,
      sample.capturedAt - last.capturedAt >= RainbowLipsGeometry.gapSeconds
    {
      history.removeAll()
    }
    history.append(sample)
    history.removeAll {
      $0.capturedAt < sample.capturedAt - RainbowLipsGeometry.historySeconds
    }

    switch mode {
    case .voice(reduceMotion: false): sendRail()
    case .voice(reduceMotion: true): sendGlow()
    case .none, .softRail, .routine, .pose: break
    }
  }

  /// Below this, in logo units, a bar is at rest: far under a pixel.
  private static let restTolerance: CGFloat = 0.1

  private func sendRail() {
    let pose = RainbowLipsGeometry.rail(history: history)
    let rest = RainbowLipsGeometry.RailPose.rest
    let active =
      zip(pose.upper + pose.lower, rest.upper + rest.lower).contains {
        abs($0 - $1) > Self.restTolerance
      } || pose.separation > Self.restTolerance
    if !active && restingCommitted { return }

    let targets = (pose.upper + pose.lower).map { $0 * scale }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for (barLayer, (target, restHeight)) in zip(allBars, zip(targets, restHeights)) {
      let current = barLayer.presentation()?.bounds.height ?? restHeight
      barLayer.add(
        Self.readingAnimation(
          keyPath: "bounds.size.height", from: current, to: target, rest: restHeight),
        forKey: Self.railKey)
    }
    let separation = pose.separation * scale
    for (lip, direction) in [(upperLip, CGFloat(1)), (lowerLip, CGFloat(-1))] {
      let base = lip.position.y
      let current = lip.presentation()?.position.y ?? base
      lip.add(
        Self.readingAnimation(
          keyPath: "position.y", from: current, to: base + direction * separation, rest: base),
        forKey: Self.railKey)
    }
    CATransaction.commit()
    restingCommitted = !active
    commitCount += 1
  }

  private func sendGlow() {
    let recent = history.suffix(RainbowLipsGeometry.glowSmoothing)
    let smoothed = recent.map { min(max($0.level, 0), 1) }.reduce(0, +) / Float(recent.count)
    let target = RainbowLipsGeometry.glowMaxOpacity * smoothed
    let active = target > 0.01
    if !active && restingCommitted { return }

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for barLayer in allBars {
      let current = barLayer.presentation()?.shadowOpacity ?? 0
      barLayer.add(
        Self.readingAnimation(
          keyPath: "shadowOpacity", from: CGFloat(current), to: CGFloat(target), rest: 0),
        forKey: Self.glowKey)
    }
    CATransaction.commit()
    restingCommitted = !active
    commitCount += 1
  }

  /// One reading: rise from where the layer is now, hold, then glide back to
  /// the model value (the logo), so an animation left alone always ends at rest.
  static func readingAnimation(
    keyPath: String, from current: CGFloat, to target: CGFloat, rest: CGFloat
  ) -> CAKeyframeAnimation {
    let animation = CAKeyframeAnimation(keyPath: keyPath)
    animation.values = [current, target, target, rest]
    animation.keyTimes = [
      0, NSNumber(value: RainbowLipsGeometry.riseKeyTime),
      NSNumber(value: RainbowLipsGeometry.holdKeyTime), 1,
    ]
    animation.duration = RainbowLipsGeometry.settleSeconds
    animation.timingFunctions = [
      CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .linear),
      CAMediaTimingFunction(name: .easeInEaseOut),
    ]
    return animation
  }
}
