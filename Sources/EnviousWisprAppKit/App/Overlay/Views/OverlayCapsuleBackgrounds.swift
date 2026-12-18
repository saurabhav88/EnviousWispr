import AppKit
import SwiftUI

// MARK: - PillEdge

/// How a pill's edge is drawn (#5354): its outline, and whether the rainbow
/// line runs along the bottom.
enum PillEdge: Equatable, Sendable {
  /// The 0.5 pt white hairline and the rainbow line every pill has always had.
  case standard
  /// The Capsule recording pill's Tune-up edge (approved Focus board): a
  /// 0.75 pt line plus a 1 pt highlight along the inside of the top edge, so
  /// the dark pill reads as a raised object without the rainbow line.
  case tuneUp

  /// The Tune-up edge replaces the rainbow line; every other pill keeps it.
  var showsRainbowLine: Bool { self == .standard }
}

// MARK: - OverlayCapsuleBackground

/// Shared capsule background with warmer dark fill, subtle border, and a
/// rainbow gradient line pulsing along the bottom edge.
struct OverlayCapsuleBackground: View {
  /// #1988: the live-preview pill is tall and full of text, and a capsule's
  /// semicircular ends eat exactly the width the text needs while crowding the
  /// first and last characters of every line. A rounded rectangle reads as a panel
  /// rather than a lozenge at that size, which is what the shape should say.
  /// Everything else keeps the capsule.
  enum CornerStyle {
    case capsule
    case rounded
    /// #4841: the recording pill's notice bubble. The capsule's dark fill and
    /// hairline on the rounded shape, in both appearances, because it sits
    /// beside a dark capsule; it never breathes.
    case bubble
  }

  var cornerStyle: CornerStyle = .capsule

  /// Whether the hairline breathes at all (#2435).
  ///
  /// **A still pill is a REQUIREMENT where this background is a picture rather
  /// than a live overlay**, and the Appearance picker draws three of them at
  /// once. Defaults to `true`, so all eight existing call sites are unchanged.
  var animatesGlow: Bool = true

  /// The outline and the rainbow line (#5354). Only the Capsule recording pill
  /// passes `.tuneUp`, which draws no line and starts no breathing loop; every
  /// other caller keeps both through this default.
  var edge: PillEdge = .standard
  @State private var glowOpacity: Double = 0.3

  /// Outcome observer for the hairline's target opacity, called every time the loop is armed or
  /// parked. Production uses the no-op default; tests use it because an off-screen
  /// `NSHostingView` does not advance a `repeatForever`, so a re-arm cannot be seen in pixels.
  /// Same shape and same reason as `RainbowLevelMeter.onHistoryChange`.
  var onGlowTarget: (Double) -> Void = { _ in }

  /// #2303: the person's own answer, alongside #2201's and #2435's.
  @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
  @Environment(\.overlayReduceMotionOverride) private var reduceMotionOverride
  private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }

  /// Every condition for the hairline to breathe, in one place. `OverlayMotion` owns the
  /// Reduce Motion half and states why the still value costs nothing here.
  private var breathes: Bool {
    edge.showsRainbowLine && animatesGlow && cornerStyle == .capsule
      && OverlayMotion.showsAmbientLoop(reduceMotion: reduceMotion)
  }

  /// The loop's own two endpoints, named so the stop branch parks on the value the loop starts
  /// from rather than on a second opinion about what "dim" means.
  private static let dimGlowOpacity: Double = 0.3
  private static let brightGlowOpacity: Double = 0.65


  /// #2201: the preview pill's rainbow hairline holds still instead of breathing
  /// on a permanent two-second loop.
  ///
  /// The loop is a nice touch on the small capsule, which shows for a moment and
  /// carries no text. On the preview pill it sits under a box that is already
  /// growing a line at a time while words arrive, and the two movements read as
  /// one restless object — the founder reported the pill "pulsing", and this is
  /// the part of that which is not the sizing defect.
  ///
  /// Mid-way between the loop's own 0.3 and 0.65 endpoints, so the line is no
  /// dimmer on average than the one it replaces.
  ///
  /// **#2435 widened it to every hairline that is not breathing, which is why it
  /// is no longer named for the preview.** A capsule drawn as a still picture in
  /// Settings would otherwise sit at `glowOpacity`'s initial 0.3 — the DIM
  /// ENDPOINT of a loop that is not running, which nobody chose and which shows
  /// the user a duller pill than the one they will get.
  private static let steadyGlowOpacity: Double = 0.5

  /// #5354 Tune-up edge, from the approved Focus board: a 0.75 pt line and a
  /// 1 pt inner top highlight.
  static let tuneUpEdgeWidth: CGFloat = 0.75
  static let tuneUpHighlight: CGFloat = 1

  private var shape: AnyShape {
    switch cornerStyle {
    case .capsule: return AnyShape(Capsule())
    case .rounded: return AnyShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    case .bubble:
      return AnyShape(RoundedRectangle(cornerRadius: PillNoticeLayout.radius, style: .continuous))
    }
  }

  /// #2204: the preview branch follows the appearance setting; the capsule does
  /// not. This type has EIGHT call sites and only `.rounded` is the preview, so
  /// every colour here is selected on `cornerStyle` and the `.capsule` values stay
  /// byte-identical for the polishing pill, the cold-start notice, the distress
  /// variant and four others — surfaces that ship to everyone, while the preview
  /// ships OFF by default and is macOS 26+.
  private var isPreview: Bool { cornerStyle == .rounded }

  /// The nine brand spectrum colors, shared with anything else that draws the
  /// rainbow gradient (#2549: the mic-permission notice's left accent bar) so
  /// there is one list to keep in sync with `brand-guide`'s `--rainbow-full`,
  /// not a second hand-copied one.
  static let rainbowColors: [Color] = [
    Color(red: 1.0, green: 0.165, blue: 0.251),  // #ff2a40 red
    Color(red: 1.0, green: 0.549, blue: 0.0),  // #ff8c00 orange
    Color(red: 1.0, green: 0.843, blue: 0.0),  // #ffd700 yellow
    Color(red: 0.678, green: 1.0, blue: 0.184),  // #adff2f yellow-green
    Color(red: 0.0, green: 0.98, blue: 0.604),  // #00fa9a mint
    Color(red: 0.0, green: 1.0, blue: 1.0),  // #00ffff cyan
    Color(red: 0.118, green: 0.565, blue: 1.0),  // #1e90ff dodger blue
    Color(red: 0.255, green: 0.412, blue: 0.882),  // #4169e1 royal blue
    Color(red: 0.541, green: 0.169, blue: 0.886),  // #8a2be2 purple
  ]

  var body: some View {
    shape
      .fill(
        isPreview
          ? AnyShapeStyle(PreviewPillPalette.surfaceStyle)
          // #4841: the notice bubble is SOLID (approved mockup), so its text
          // keeps the same contrast whatever the window behind it shows.
          : AnyShapeStyle(
            Color(red: 0.078, green: 0.078, blue: 0.11).opacity(cornerStyle == .bubble ? 1 : 0.82))
      )
      // `strokeBorder` needs an insettable shape, which the type-erased `AnyShape`
      // is not, so the two concrete shapes are named here. Kept as `strokeBorder`
      // rather than switching both to `stroke`: the capsule is shipped UI and its
      // border should stay exactly where it already sits.
      .overlay(
        Group {
          switch cornerStyle {
          case .capsule where edge == .tuneUp:
            Capsule().strokeBorder(Color.pillCapsuleEdge, lineWidth: Self.tuneUpEdgeWidth)
            // The approved board's inset top highlight: the capsule's inside
            // minus the same shape one point lower leaves a thin top crescent.
            Capsule().inset(by: Self.tuneUpEdgeWidth)
              .subtracting(
                Capsule().inset(by: Self.tuneUpEdgeWidth).offset(x: 0, y: Self.tuneUpHighlight)
              )
              .fill(Color.pillCapsuleHighlight)
          case .capsule:
            Capsule().strokeBorder(Color.white.opacity(0.1), lineWidth: 0.5)
          case .bubble:
            RoundedRectangle(cornerRadius: PillNoticeLayout.radius, style: .continuous)
              .strokeBorder(Color.white.opacity(0.1), lineWidth: 0.5)
          case .rounded:
            RoundedRectangle(cornerRadius: 16, style: .continuous)
              .strokeBorder(PreviewPillPalette.border, lineWidth: 0.5)
          }
        }
      )
      .overlay(alignment: .bottom) {
        if edge.showsRainbowLine {
          LinearGradient(
            colors: [.clear] + Self.rainbowColors + [.clear],
            startPoint: .leading,
            endPoint: .trailing
          )
          .frame(height: 1)
          // Breathing is the ONLY case that reads the animated value. Everything
          // else (the reading well, and any capsule asked to hold still) takes
          // the chosen steady one.
          .opacity(breathes ? glowOpacity : Self.steadyGlowOpacity)
          .padding(.horizontal, 20)
          .offset(y: -1)
        }
      }
      // #2201: only the capsule breathes. Arming a `repeatForever` for the
      // preview would keep it re-rendering whether or not anything read
      // `glowOpacity`, and the point of this chunk is that the preview pill
      // stops moving on its own.
      //
      // `initial: true` keeps the appear case, so arming and re-arming stay one mechanism
      // rather than two. `OverlayMotion.syncAmbientLoop` owns both directions and records why
      // the loop is keyed to the SETTING rather than to this view's appearance.
      .onChange(of: breathes, initial: true) { _, _ in
        OverlayMotion.syncAmbientLoop(
          enabled: breathes, opacity: $glowOpacity,
          dim: Self.dimGlowOpacity, bright: Self.brightGlowOpacity,
          duration: 2, onTarget: onGlowTarget)
      }
      .accessibilityHidden(true)
  }
}

// MARK: - DistressCapsuleBackground

/// Capsule background for interruption warnings: red glow instead of rainbow.
struct DistressCapsuleBackground: View {
  @State private var glowOpacity: Double = 0.3

  /// Outcome observer for the target opacity, armed or parked. Production uses the no-op
  /// default; the reason it exists is recorded on `OverlayCapsuleBackground.onGlowTarget`.
  var onGlowTarget: (Double) -> Void = { _ in }

  /// #2303. The red hairline pulses to draw the eye; the RED is what says something is wrong,
  /// and it survives holding still.
  @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
  @Environment(\.overlayReduceMotionOverride) private var reduceMotionOverride
  private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }

  /// Mid-point of this pulse's own 0.3-to-0.6 endpoints, for the same reason
  /// `OverlayCapsuleBackground.steadyGlowOpacity` is the mid-point of its loop: a still line is
  /// no dimmer on average than the moving one it replaces.
  private static let steadyGlowOpacity: Double = 0.45

  /// Whether the red hairline pulses at all.
  private var pulses: Bool { OverlayMotion.showsAmbientLoop(reduceMotion: reduceMotion) }

  /// The pulse's own two endpoints. Same reason as the rainbow hairline's pair above.
  private static let dimGlowOpacity: Double = 0.3
  private static let brightGlowOpacity: Double = 0.6


  var body: some View {
    Capsule()
      .fill(Color(red: 0.078, green: 0.078, blue: 0.11).opacity(0.82))
      .overlay(
        Capsule()
          .strokeBorder(Color.white.opacity(0.1), lineWidth: 0.5)
      )
      .overlay(alignment: .bottom) {
        LinearGradient(
          colors: [
            .clear,
            Color(red: 1.0, green: 0.165, blue: 0.251),
            Color(red: 1.0, green: 0.27, blue: 0.27),
            Color(red: 1.0, green: 0.165, blue: 0.251),
            .clear,
          ],
          startPoint: .leading,
          endPoint: .trailing
        )
        .frame(height: 1)
        // The still value is chosen HERE rather than in the arming closure, so a person with
        // Reduce Motion on gets it on the FIRST frame — the same shape the rainbow hairline
        // above already uses.
        .opacity(pulses ? glowOpacity : Self.steadyGlowOpacity)
        .padding(.horizontal, 20)
        .offset(y: -1)
      }
      .onChange(of: pulses, initial: true) { _, _ in
        OverlayMotion.syncAmbientLoop(
          enabled: pulses, opacity: $glowOpacity,
          dim: Self.dimGlowOpacity, bright: Self.brightGlowOpacity,
          duration: 0.4, onTarget: onGlowTarget)
      }
      .accessibilityHidden(true)
  }
}
