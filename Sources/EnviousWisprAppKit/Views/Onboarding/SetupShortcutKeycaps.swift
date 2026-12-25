import AppKit
import EnviousWisprServices
import SwiftUI

struct SetupShortcutKeycap: View {
  let display: String
  /// #4590: the key's name in words ("Right Option") under the symbols, when it has one.
  var name: LocalizedStringKey? = nil
  let isCapturing: Bool
  let isDown: Bool
  var reduceMotion = false
  /// #5459: the pointer is over the key. Its rim turns accent, as Setup's other buttons do.
  var isHovering = false
  /// When capture began: the pulse and the caret start from their first frame there.
  @State private var captureStart = Date()

  private var shape: RoundedRectangle {
    RoundedRectangle(cornerRadius: DesignRadius.xxl, style: .continuous)
  }

  var body: some View {
    legend
      .foregroundStyle(Color.obAccent)
      .padding(.horizontal, DesignSpacing.xl)
      .frame(width: ShortcutLayout.mainWidth, height: ShortcutLayout.mainHeight)
      .background { face }
      .overlay {
        shape.strokeBorder(
          isCapturing || isDown
            ? Color.obAccent
            : (isHovering ? Color.obAccent.opacity(0.72) : Color.firstRunAccentSoft),
          lineWidth: DesignSpacing.xxs
        ).allowsHitTesting(false)
      }
      .shadow(
        color: Color.obAccent.opacity(isCapturing || isDown ? 0 : 0.12),
        radius: DesignRadius.lg, y: 3
      )
      .background { if isCapturing && !reduceMotion { pulse } }
      .overlay {
        if Self.showsRings(isCapturing: isCapturing, reduceMotion: reduceMotion) {
          SetupKeyRings().allowsHitTesting(false).accessibilityHidden(true)
        }
      }
      .onChange(of: isCapturing) { _, capturing in if capturing { captureStart = Date() } }
      .contentShape(shape)
      .overlay(alignment: .topTrailing) {
        if !isCapturing { changeBadge }
      }
  }

  /// #5459: the soft ring that says "click me" ripples only while the key is at rest. While the
  /// page waits for a key the capture pulse replaces it, and Reduce Motion shows neither.
  static func showsRings(isCapturing: Bool, reduceMotion: Bool) -> Bool {
    !isCapturing && !reduceMotion
  }

  /// Mockup obPulse: while waiting for a new key, a soft accent glow grows to 6 points and back
  /// every 1.6 s.
  private var pulse: some View {
    TimelineView(.animation) { timeline in
      let p = SetupMotion.pulse(at: max(0, timeline.date.timeIntervalSince(captureStart)))
      // Drawn behind the key: the stroke's outer half is the 0 to 6 point ring.
      shape.stroke(Color.obAccent.opacity(0.12), lineWidth: 12 * p)
    }
    .allowsHitTesting(false)
  }

  /// Mockup obCaret: on until 45%, fading out by 50% of each second.
  private static let caretTrack = FilmTrack(
    FilmEase(0.42, 0, 0.58, 1), (0, 1), (0.45, 1), (0.5, 0), (1, 0))

  @ViewBuilder
  private var legend: some View {
    if isCapturing {
      HStack(spacing: DesignSpacing.sm) {
        Text("Press a key").font(.firstRunLabel)
        // Mockup obCaret: the caret blinks once a second (on for the first half).
        TimelineView(.animation(paused: reduceMotion)) { timeline in
          let phase = max(0, timeline.date.timeIntervalSince(captureStart))
            .truncatingRemainder(dividingBy: 1)
          Capsule().fill(Color.obAccent)
            .frame(width: DesignSpacing.xxs, height: ShortcutLayout.caretHeight)
            .opacity(reduceMotion ? 1 : Self.caretTrack.value(at: phase))
        }
      }
    } else {
      VStack(spacing: 0) {
        Text(verbatim: display)
          .font(.firstRunDisplay)
          .lineLimit(1)
          .minimumScaleFactor(0.5)
        if let name {
          Text(name)
            .font(.firstRunCaption.weight(.semibold))
            .foregroundStyle(Color.obTextSecondary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .accessibilityHidden(true)  // the key button already speaks its name
        }
      }
    }
  }

  @ViewBuilder
  private var face: some View {
    if isCapturing {
      shape.fill(Color.firstRunAccentSoft)
    } else {
      shape.fill(ShortcutLayout.keyFace)
    }
  }

  private var changeBadge: some View {
    let badge = HStack(spacing: DesignSpacing.xs) {
      Image(systemName: "pencil")
      Text("CHANGE").tracking(CGFloat(0.8))
    }
      .font(.firstRunEyebrow)
      .foregroundStyle(Color.firstRunOnAccent)
      .padding(.horizontal, DesignSpacing.md)
      .frame(height: SetupMetrics.tagHeight)
      .background { Capsule().fill(Color.obAccent) }
    return
      badge
      // Centered on the key's top edge, so it stays clear of the symbols inside.
      .offset(x: DesignSpacing.xl, y: -SetupMetrics.tagHeight / 2)
      .accessibilityHidden(true)
      .allowsHitTesting(false)
  }
}

enum ShortcutLayout {
  static let cardWidth: CGFloat = 380
  static let cardInset: CGFloat = 20
  static let mainWidth: CGFloat = 168
  static let mainHeight: CGFloat = 68
  static let caretHeight: CGFloat = 18
  static let keyboardKeySize: CGFloat = 40
  /// #5459 mockup: the check badge on the chosen key in the row (18).
  static let keyCheckBadge: CGFloat = 18
  static let keyFace = LinearGradient(
    colors: [.obKeycapTop, .obSurface], startPoint: .top, endPoint: .bottom)
}

/// The mockup's seven-key row. The spacebar is scenery. Every selectable key goes through
/// the same owner acceptance as a captured key.
enum SetupShortcutKey: CaseIterable {
  case function, control, leftOption, leftCommand, space, rightCommand, rightOption

  var code: UInt16? {
    switch self {
    case .function: ModifierKeyCodes.globe
    case .control: ModifierKeyCodes.leftControl
    case .leftOption: ModifierKeyCodes.leftOption
    case .leftCommand: ModifierKeyCodes.leftCommand
    case .space: nil
    case .rightCommand: ModifierKeyCodes.rightCommand
    case .rightOption: ModifierKeyCodes.rightOption
    }
  }

  var name: LocalizedStringKey {
    switch self {
    case .function: "fn"
    case .control: "Control"
    case .leftOption: "Left Option"
    case .leftCommand: "Left Command"
    case .space: "Space"
    case .rightCommand: "Right Command"
    case .rightOption: "Right Option"
    }
  }

  var glyph: String {
    switch self {
    case .function: "fn"
    case .control: "⌃"
    case .leftOption, .rightOption: "⌥"
    case .leftCommand, .rightCommand: "⌘"
    case .space: "␣"
    }
  }

  /// `hovering`: #5459, the pointer is over a key that is not chosen: accent symbol, soft accent
  /// face, a full accent rim and a soft accent glow, so the row reads as clickable (founder
  /// 2026-12-18: the earlier 72% rim alone was too faint). The chosen key does not change.
  func face(selected: Bool, hovering: Bool = false) -> some View {
    let shape = RoundedRectangle(cornerRadius: DesignRadius.md, style: .continuous)
    let lit = hovering && !selected && code != nil
    return Text(verbatim: glyph)
      .font(self == .function ? .firstRunCaption.weight(.semibold) : .firstRunSay)
      .foregroundStyle(
        selected
          ? Color.firstRunOnAccent
          : (lit ? Color.obAccent : (code == nil ? Color.obTextSecondary : Color.obTextPrimary))
      )
      .frame(
        width: code == nil ? nil : ShortcutLayout.keyboardKeySize,
        height: ShortcutLayout.keyboardKeySize
      )
      .frame(maxWidth: code == nil ? .infinity : nil)
      .background {
        if selected {
          shape.fill(Color.obAccent)
        } else {
          shape.fill(ShortcutLayout.keyFace)
          if lit { shape.fill(Color.firstRunAccentSoft) }
        }
      }
      .overlay {
        shape.strokeBorder(
          selected || lit ? Color.obAccent : Color.firstRunRule,
          lineWidth: DesignSpacing.xxs
        )
        .allowsHitTesting(false)
      }
      .shadow(color: Color.obAccent.opacity(lit ? 0.28 : 0), radius: DesignRadius.md, y: 2)
      .overlay(alignment: .topTrailing) { if selected { Self.checkBadge } }
      .contentShape(shape)
  }

  /// #5459 mockup `.sel::after`: an accent circle with a check, cut out of the card by a card-
  /// colored rim. The key's button already reads as selected to VoiceOver.
  private static var checkBadge: some View {
    Image(systemName: "checkmark")
      .font(.firstRunEyebrow)
      .foregroundStyle(Color.firstRunOnAccent)
      .frame(width: ShortcutLayout.keyCheckBadge, height: ShortcutLayout.keyCheckBadge)
      .background { Circle().fill(Color.obAccent) }
      .overlay { Circle().strokeBorder(Color.obCardBg, lineWidth: DesignSpacing.xxs) }
      .offset(x: DesignSpacing.sm, y: -DesignSpacing.md)
      .accessibilityHidden(true)
      .allowsHitTesting(false)
  }
}

/// #5459 mockup `.ring`: two accent rings in the keycap's shape grow from its edge to 1.22 x 1.45
/// while fading from 55% to nothing over the first 45% of a 3.2 s cycle, then wait; the second
/// starts 0.35 s after the first. The render server plays them (Core Animation, like the lips), so
/// the app draws nothing per frame and a busy main thread cannot stall them.
struct SetupKeyRings: NSViewRepresentable {
  func makeNSView(context: Context) -> SetupKeyRingsView { SetupKeyRingsView() }
  func updateNSView(_ view: SetupKeyRingsView, context: Context) {}
}

final class SetupKeyRingsView: NSView {
  static let period: CFTimeInterval = 3.2
  static let fadeEnd: Double = 0.45
  static let startOpacity: Float = 0.55
  static let endScaleX: CGFloat = 1.22
  static let endScaleY: CGFloat = 1.45
  static let secondDelay: CFTimeInterval = 0.35
  static let animationKey = "ring"

  /// The two rings, first to start first. Read by tests.
  let rings = [CALayer(), CALayer()]

  init() {
    super.init(frame: .zero)
    wantsLayer = true
    clipsToBounds = false
    for ring in rings {
      ring.cornerRadius = DesignRadius.xxl
      ring.cornerCurve = .continuous
      ring.borderWidth = DesignSpacing.xxs
      ring.opacity = 0  // between cycles and before the second ring's delay
      layer?.addSublayer(ring)
    }
    applyColor()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  /// Decorative: clicks reach the key underneath.
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func isAccessibilityElement() -> Bool { false }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for ring in rings { ring.frame = bounds }
    CATransaction.commit()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    applyColor()
  }

  /// Off screen nothing repeats; back in a window the ripple starts over from its first ring.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    for ring in rings { ring.removeAnimation(forKey: Self.animationKey) }
    guard window != nil else { return }
    let now = layer?.convertTime(CACurrentMediaTime(), from: nil) ?? CACurrentMediaTime()
    for (i, ring) in rings.enumerated() {
      let ripple = Self.ripple()
      ripple.beginTime = now + Double(i) * Self.secondDelay
      ring.add(ripple, forKey: Self.animationKey)
    }
  }

  private func applyColor() {
    var color: CGColor?
    effectiveAppearance.performAsCurrentDrawingAppearance {
      color = NSColor(Color.obAccent).cgColor
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for ring in rings { ring.borderColor = color }
    CATransaction.commit()
  }

  /// One ring's cycle: CSS `ease-out` from the key's edge to full size, then a held, hidden wait.
  static func ripple() -> CAAnimationGroup {
    func track(_ keyPath: String, _ values: [Any]) -> CAKeyframeAnimation {
      let animation = CAKeyframeAnimation(keyPath: keyPath)
      animation.values = values
      animation.keyTimes = [0, NSNumber(value: fadeEnd), 1]
      animation.timingFunctions = [
        CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .linear),
      ]
      return animation
    }
    let group = CAAnimationGroup()
    group.animations = [
      track("opacity", [startOpacity, Float(0), Float(0)]),
      track("transform.scale.x", [CGFloat(1), endScaleX, endScaleX]),
      track("transform.scale.y", [CGFloat(1), endScaleY, endScaleY]),
    ]
    group.duration = period
    group.repeatCount = .infinity
    group.isRemovedOnCompletion = false
    return group
  }
}

/// #5459: one key of the "popular keys" row as a button that lights up under the pointer.
struct SetupKeyRowButton: View {
  let key: SetupShortcutKey
  let selected: Bool
  let reduceMotion: Bool
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    Button(action: action) {
      key.face(selected: selected, hovering: hovering)
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .animation(reduceMotion ? nil : SettingsHover.animation, value: hovering)
  }
}
