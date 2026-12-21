import AppKit

/// The confetti around the star card (#5582): small bars in the logo's colors, two thirds of them
/// behind the card and one third in front.
///
/// The card's window is exactly as big as the card and takes clicks on everything it draws, so the
/// bars get two windows of their own that ignore the mouse. They live for one burst and leave.
@MainActor
final class StarPartyConfetti {
  /// The burst starts with the card's pop, and the last bar is gone this long after it starts.
  private static let seconds: TimeInterval = 2.2
  private static let bars = 54
  private static let stage = CGSize(width: 940, height: 580)
  /// How far the stage reaches above the card, for bars that fly up.
  private static let headroom: CGFloat = 40

  private let makePanel: @MainActor () -> any OverlayPanelDriving
  private var panels: [any OverlayPanelDriving] = []
  private var ending: Task<Void, Never>?

  init(makePanel: @escaping @MainActor () -> any OverlayPanelDriving) {
    self.makePanel = makePanel
  }

  /// One burst around `card` (screen coordinates).
  func start(around card: CGRect) {
    stop()
    let frame = CGRect(
      x: card.midX - Self.stage.width / 2, y: card.maxY + Self.headroom - Self.stage.height,
      width: Self.stage.width, height: Self.stage.height)
    // The card floats at `.floating`: one level below is still above every ordinary window.
    let card = NSWindow.Level.floating.rawValue
    let inFront = { (bar: Int) in bar.isMultiple(of: 3) }
    panels = [
      panel(level: card - 1, frame: frame, bars: (0..<Self.bars).filter { !inFront($0) }),
      panel(level: card + 1, frame: frame, bars: (0..<Self.bars).filter(inFront)),
    ]
    panels.forEach { $0.orderFrontRegardless() }
    ending = Task { [weak self] in
      try? await Task.sleep(for: .seconds(StarPartyCardView.popDelay + Self.seconds + 0.2))
      guard !Task.isCancelled else { return }
      self?.stop()
    }
  }

  func stop() {
    ending?.cancel()
    ending = nil
    panels.forEach { $0.orderOut() }
    panels = []
  }

  private func panel(level: Int, frame: CGRect, bars: [Int]) -> any OverlayPanelDriving {
    let panel = makePanel()
    panel.isReleasedWhenClosed = false
    panel.level = NSWindow.Level(rawValue: level)
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.ignoresMouseEvents = true
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    panel.setAccessibilityIdentifier("starParty.confetti")
    let view = NSView(frame: CGRect(origin: .zero, size: frame.size))
    view.wantsLayer = true
    let start = CACurrentMediaTime() + StarPartyCardView.popDelay
    for bar in bars { view.layer?.addSublayer(Self.layer(bar: bar, start: start)) }
    panel.contentView = view
    panel.setFrame(frame, display: true)
    return panel
  }

  // MARK: One bar

  /// The mock-up's bar, `index` 0 to 53: it flies out from beside the lips, slows down, falls,
  /// swings and fades. Its whole flight is handed to Core Animation at once, so a busy app cannot
  /// stop it in the air.
  private static func layer(bar index: Int, start: TimeInterval) -> CALayer {
    let i = Double(index)
    let goesRight = !index.isMultiple(of: 2)
    let side: Double = goesRight ? 1 : -1
    let angle = (goesRight ? 0 : Double.pi) + (goesRight ? -1 : 1) * (noise(i) * 1.25 - 0.3)
    let speed = 330 + noise(i + 99) * 560
    let x0 = stage.width / 2 + side * (20 + noise(i + 7) * 60)
    let y0 = headroom + 88
    let vx = cos(angle) * speed
    let vy = -abs(sin(angle)) * speed * 0.42 * (noise(i + 3) < 0.8 ? 1 : -1)
    let tilt = noise(i + 5) * 6.3
    let spin = (noise(i + 17) - 0.5) * 13
    let length = seconds - noise(i + 61) * 0.09

    var positions: [CGPoint] = []
    var transforms: [CATransform3D] = []
    var opacities: [Double] = []
    let steps = 66
    for step in 0...steps {
      let t = length * Double(step) / Double(steps)
      let drag = (1 - exp(-2.6 * t)) / 2.6
      let y = y0 + vy * drag + 105 * t * t
      positions.append(
        CGPoint(x: x0 + vx * drag + sin(t * 5 + tilt) * 7, y: stage.height - y))
      // Layer angles grow the other way round, because layer y grows up.
      let turn = CATransform3DMakeRotation(-(tilt + spin * t), 0, 0, 1)
      transforms.append(CATransform3DScale(turn, 1, 0.35 + 0.65 * abs(cos(t * 6 + tilt)), 1))
      opacities.append(max(0, min(1, (length - t) / 0.7)))
    }

    let flight = CAAnimationGroup()
    flight.animations = [
      keyframes("position", positions), keyframes("transform", transforms),
      keyframes("opacity", opacities),
    ]
    flight.duration = length
    flight.beginTime = start + (seconds - length)

    let bar = CALayer()
    bar.bounds = CGRect(x: 0, y: 0, width: 5, height: 8 + noise(i + 31) * 9)
    bar.cornerRadius = bar.bounds.width / 3
    bar.backgroundColor = RainbowLipsGeometry.upper[index % 9].cgColor
    // Nothing before its start and nothing after its end.
    bar.opacity = 0
    bar.add(flight, forKey: "flight")
    return bar
  }

  private static func keyframes(_ keyPath: String, _ values: [Any]) -> CAKeyframeAnimation {
    let animation = CAKeyframeAnimation(keyPath: keyPath)
    animation.values = values
    animation.calculationMode = .linear
    return animation
  }

  /// The mock-up's fixed noise, 0 to 1: every burst is the approved one.
  static func noise(_ k: Double) -> Double {
    let x = sin(k * 12.9898 + 3.1) * 43758.5453
    return x - floor(x)
  }
}
