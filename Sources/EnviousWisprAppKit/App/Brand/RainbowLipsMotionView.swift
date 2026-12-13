import AppKit
import EnviousWisprCore
import QuartzCore
import SwiftUI

// MARK: - RainbowLipsMotionView

/// The rainbow lips in motion (#5354): the recording pill's voice (the Rail) and
/// the waiting screens' gentle wave (the soft rail).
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

  /// Fresh readings, oldest first.
  private var history: [AudioLevelSample] = []
  /// The capture time of the newest reading fed. A reading is fresh only when
  /// its capture time is later; `.none` (time 0) never is.
  private var newestCapturedAt: TimeInterval = 0
  /// True when the last thing sent was a glide back to the logo, so a quiet
  /// reading has nothing to send.
  private var restingCommitted = true

  /// Animation keys, one per motion. Read by tests.
  static let railKey = "rail"
  static let glowKey = "glow"
  static let softKey = "soft"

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

  /// A repeating soft rail is re-added if the view comes back to a window
  /// without it, so a waiting screen shown twice still waves.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil, case .softRail(reduceMotion: false) = mode,
      upperBars.first?.animation(forKey: Self.softKey) == nil
    {
      startSoftRail()
    }
  }

  func resize(to newSize: CGFloat) {
    guard newSize != size else { return }
    size = newSize
    let oldMode = mode
    mode = .none
    buildLayers()
    invalidateIntrinsicContentSize()
    // Rebuilt layers carry no animation: start the current mode again.
    switch oldMode {
    case .none: break
    case .voice(let reduceMotion): enter(.voice(reduceMotion: reduceMotion))
    case .softRail(let reduceMotion): enter(.softRail(reduceMotion: reduceMotion))
    }
  }

  func apply(motion: RainbowLipsMotionView.Motion, reduceMotion: Bool) {
    switch motion {
    case .voice(let sample):
      enter(.voice(reduceMotion: reduceMotion))
      feed(sample)
    case .softRail:
      enter(.softRail(reduceMotion: reduceMotion))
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
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for barLayer in allBars {
      barLayer.removeAnimation(forKey: Self.railKey)
      barLayer.removeAnimation(forKey: Self.glowKey)
      barLayer.removeAnimation(forKey: Self.softKey)
      barLayer.shadowOpacity = 0
      barLayer.shadowPath = nil
    }
    upperLip.removeAnimation(forKey: Self.railKey)
    lowerLip.removeAnimation(forKey: Self.railKey)
    CATransaction.commit()
    history = []
    newestCapturedAt = 0
    restingCommitted = true
    mode = newMode

    switch newMode {
    case .none, .voice(reduceMotion: false), .softRail(reduceMotion: true):
      break
    case .voice(reduceMotion: true):
      prepareGlow()
    case .softRail(reduceMotion: false):
      startSoftRail()
    }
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
    guard sample.capturedAt > newestCapturedAt else { return }
    if let last = history.last,
      sample.capturedAt - last.capturedAt >= RainbowLipsGeometry.gapSeconds
    {
      history.removeAll()
    }
    history.append(sample)
    history.removeAll {
      $0.capturedAt < sample.capturedAt - RainbowLipsGeometry.historySeconds
    }
    newestCapturedAt = sample.capturedAt

    switch mode {
    case .voice(reduceMotion: false): sendRail()
    case .voice(reduceMotion: true): sendGlow()
    case .none, .softRail: break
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
