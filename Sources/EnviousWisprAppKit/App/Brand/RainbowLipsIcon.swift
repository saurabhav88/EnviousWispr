import AppKit
import SwiftUI

// MARK: - RainbowLipsIcon

/// The rainbow lips mark, drawn STILL: always the full logo (#5354).
///
/// Before #5354 this view also moved, scaling its bars with an audio level. That
/// moved to `RainbowLipsMotionView`, which runs on Core Animation so it keeps
/// settling while the app is busy; this view keeps every still form, and both
/// read the bar table in `RainbowLipsGeometry`.
///
/// **It is NOT shared with the menu bar.** `MenuBarIconAnimator.renderRecordingLips`
/// draws its own hardcoded bar heights and is static by design; its own comment
/// says so. The two match on geometry and colour, never on code.
struct RainbowLipsIcon: View {

  /// What the still mark says.
  enum Tone: Equatable, Sendable {
    /// The brand logo in its rainbow colours.
    case rainbow
    /// Every bar red and blinking: something interrupted the recording.
    case distress
    /// #4841: the microphone is sending exact digital silence. Grey, matching
    /// the approved silent-mic mockup. Drawn here, not with a `.grayscale`
    /// modifier, because the lips are a `Canvas`.
    case silent
  }

  let size: CGFloat
  var tone: Tone = .rainbow

  private static let distressRed = Color(red: 1.0, green: 0.165, blue: 0.251)
  /// #4841: the approved mockup's grayscale lips at 50 % opacity, on the
  /// capsule's dark fill.
  private static let silentGrey = Color(white: 0.6).opacity(0.5)

  /// #2303. The PULSE is decoration; the red bars are the signal and they read the same held
  /// still. `OverlayMotion` records why.
  @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
  @Environment(\.overlayReduceMotionOverride) private var reduceMotionOverride
  private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }

  /// Mid-point of the pulse's own 0.4-to-1.0 range, so the still lips are no dimmer on average
  /// than the pulsing ones they replace.
  private static let steadyDistressOpacity: Double = 0.7

  var body: some View {
    switch tone {
    case .distress:
      if OverlayMotion.showsAmbientLoop(reduceMotion: reduceMotion) {
        // TimelineView drives continuous redraw; Canvas does not respond to @State animation.
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
          let phase = timeline.date.timeIntervalSinceReferenceDate
          let pulseOpacity = 0.4 + 0.6 * (0.5 + 0.5 * sin(phase * .pi / 0.35))
          lipsCanvas(barColorOverride: Self.distressRed)
            .opacity(pulseOpacity)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
      } else {
        lipsCanvas(barColorOverride: Self.distressRed)
          .opacity(Self.steadyDistressOpacity)
          .frame(width: size, height: size)
          .accessibilityHidden(true)
      }
    case .silent:
      lipsCanvas(barColorOverride: Self.silentGrey)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    case .rainbow:
      lipsCanvas(barColorOverride: nil)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
  }

  /// The full logo. When `barColorOverride` is non-nil every bar uses it instead
  /// of its rainbow colour.
  private func lipsCanvas(barColorOverride: Color?) -> some View {
    let scale = size / RainbowLipsGeometry.canvas
    return Canvas { context, _ in
      let barW = RainbowLipsGeometry.barWidth * scale
      let cornerRadius = RainbowLipsGeometry.cornerRadius * scale
      for bar in RainbowLipsGeometry.upper + RainbowLipsGeometry.lower {
        let rect = CGRect(x: bar.x * scale, y: bar.y * scale, width: barW, height: bar.h * scale)
        let barPath = Path(roundedRect: rect, cornerRadius: cornerRadius)
        context.fill(barPath, with: .color(barColorOverride ?? bar.color))
      }
    }
  }
}
