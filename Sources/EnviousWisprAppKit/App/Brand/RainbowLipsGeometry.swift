import CoreGraphics
import EnviousWisprCore
import SwiftUI

// MARK: - RainbowLipsGeometry

/// #5354: the one owner of the rainbow lips' numbers: the bar table every lips
/// drawing reads, and every number the lips move by.
///
/// The still drawing (`RainbowLipsIcon`) and the moving one
/// (`RainbowLipsMotionView`) both read this table, so the two can never draw a
/// different logo. At rest every bar is exactly its row below: the full logo.
///
/// Units are LOGO UNITS: the logo is drawn in a 64 x 64 box, y grows DOWN, and a
/// view scales by `size / canvas`.
enum RainbowLipsGeometry {

  /// One bar: its left edge, its top, its height, and its colour.
  struct Bar: Sendable {
    let x: CGFloat
    let y: CGFloat
    let h: CGFloat
    let red: Double
    let green: Double
    let blue: Double

    var color: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: 1) }
    var cgColor: CGColor { CGColor(srgbRed: red, green: green, blue: blue, alpha: 1) }
  }

  /// The drawing box, in logo units.
  static let canvas: CGFloat = 64
  static let barWidth: CGFloat = 4.5
  static let cornerRadius: CGFloat = 1.5

  /// The upper lip, left to right. Values moved unchanged from the table the
  /// Canvas drawing used before #5354.
  static let upper: [Bar] = [
    Bar(x: 4, y: 22.25, h: 5, red: 1.0, green: 0.165, blue: 0.251),
    Bar(x: 10, y: 17.6375, h: 8, red: 1.0, green: 0.549, blue: 0.0),
    Bar(x: 16, y: 12.04, h: 12, red: 1.0, green: 0.843, blue: 0.0),
    Bar(x: 22, y: 16.96, h: 9, red: 0.678, green: 1.0, blue: 0.184),
    Bar(x: 28, y: 21.5575, h: 6, red: 0.0, green: 0.98, blue: 0.604),
    Bar(x: 34, y: 16.96, h: 9, red: 0.0, green: 1.0, blue: 1.0),
    Bar(x: 40, y: 12.04, h: 12, red: 0.118, green: 0.565, blue: 1.0),
    Bar(x: 46, y: 17.6375, h: 8, red: 0.255, green: 0.412, blue: 0.882),
    Bar(x: 52, y: 22.25, h: 5, red: 0.541, green: 0.169, blue: 0.886),
  ]

  /// The lower lip, left to right.
  static let lower: [Bar] = [
    Bar(x: 4, y: 30.25, h: 5, red: 0.255, green: 0.412, blue: 0.882),
    Bar(x: 10, y: 28.6375, h: 9, red: 0.118, green: 0.565, blue: 1.0),
    Bar(x: 16, y: 27.04, h: 12, red: 0.0, green: 1.0, blue: 1.0),
    Bar(x: 22, y: 28.96, h: 15, red: 0.0, green: 0.98, blue: 0.604),
    Bar(x: 28, y: 30.5575, h: 17, red: 0.678, green: 1.0, blue: 0.184),
    Bar(x: 34, y: 28.96, h: 15, red: 1.0, green: 0.843, blue: 0.0),
    Bar(x: 40, y: 27.04, h: 12, red: 1.0, green: 0.549, blue: 0.0),
    Bar(x: 46, y: 28.6375, h: 9, red: 1.0, green: 0.165, blue: 0.251),
    Bar(x: 52, y: 30.25, h: 5, red: 0.541, green: 0.169, blue: 0.886),
  ]

  // MARK: Rail (the recording pill's voice motion)

  /// How strongly each bar answers, left to right: the middle most, the ends least.
  static let envelope: [CGFloat] = [0.62, 0.72, 0.84, 0.94, 1, 0.94, 0.84, 0.72, 0.62]
  /// The wave rolls right to left: bar i shows the voice from `(8 - i) * step` ago.
  static let stepSeconds: TimeInterval = 0.06
  /// The lower lip shows what the upper lip showed this much earlier.
  static let lowerLagSeconds: TimeInterval = 0.12
  /// Extra height at full voice, in logo units.
  static let upperGain: CGFloat = 10
  static let lowerGain: CGFloat = 9
  /// How far each lip moves away from the middle at full voice, in logo units.
  static let separationGain: CGFloat = 1.6

  /// One reading's animation: rise by 60 ms, hold to 150 ms, back at the logo by
  /// 500 ms. A newer reading replaces it from wherever the bar is.
  static let riseKeyTime: Double = 0.12
  static let holdKeyTime: Double = 0.3
  static let settleSeconds: TimeInterval = 0.5

  /// Two readings this far apart in capture time are not one wave: the history
  /// before the gap is dropped, so old loud readings never replay.
  static let gapSeconds: TimeInterval = 0.15
  /// The oldest reading any bar can need, with room for one more reading.
  static let historySeconds: TimeInterval =
    8 * stepSeconds + lowerLagSeconds + gapSeconds
  /// A reading counts for a moment this close to it. Half the 50 ms poll.
  static let readingTolerance: TimeInterval = 0.025

  /// Where the bars go for one reading, in logo units.
  struct RailPose: Equatable, Sendable {
    /// Upper bar heights, left to right.
    let upper: [CGFloat]
    /// Lower bar heights, left to right.
    let lower: [CGFloat]
    /// How far each lip moves away from the middle.
    let separation: CGFloat

    /// Every bar at its logo height and the lips together.
    static let rest = RailPose(
      upper: RainbowLipsGeometry.upper.map(\.h), lower: RainbowLipsGeometry.lower.map(\.h),
      separation: 0)
  }

  /// The level heard `secondsAgo` before the newest reading in `history`
  /// (oldest first): the latest reading taken at or before that moment. Zero when
  /// the history does not reach back that far.
  static func level(in history: [AudioLevelSample], secondsAgo: TimeInterval) -> CGFloat {
    guard let newest = history.last else { return 0 }
    let moment = newest.capturedAt - secondsAgo + readingTolerance
    guard let reading = history.last(where: { $0.capturedAt <= moment }) else { return 0 }
    return CGFloat(min(max(reading.level, 0), 1))
  }

  /// Pure: the pose for a reading history (oldest first, newest last).
  static func rail(history: [AudioLevelSample]) -> RailPose {
    var upperHeights: [CGFloat] = []
    var lowerHeights: [CGFloat] = []
    for i in 0..<9 {
      let ago = Double(8 - i) * stepSeconds
      let gu = level(in: history, secondsAgo: ago) * envelope[i]
      let gl = level(in: history, secondsAgo: ago + lowerLagSeconds) * envelope[i]
      upperHeights.append(upper[i].h + upperGain * gu)
      lowerHeights.append(lower[i].h + lowerGain * gl)
    }
    return RailPose(
      upper: upperHeights, lower: lowerHeights,
      separation: separationGain * level(in: history, secondsAgo: 0))
  }

  // MARK: Soft rail (waiting screens: the same roll on a fixed timer)

  static let softPeriod: TimeInterval = 1.4
  static let softStep: TimeInterval = 0.12
  static let softLowerLag: TimeInterval = 0.12
  static let softAmplitude: CGFloat = 0.5
  /// Points sampled over one period; the first and last are equal, so the loop
  /// has no seam.
  static let softSamples = 16

  /// Pure: the soft rail's gain, 0 to `softAmplitude * envelope[bar]`, for one bar
  /// at time `t`. The bar's delay lives here and only here.
  static func softGain(bar: Int, lower: Bool, t: TimeInterval) -> CGFloat {
    let delay = Double(8 - bar) * softStep + (lower ? softLowerLag : 0)
    let wave = 0.5 - 0.5 * cos(2 * Double.pi * (t - delay) / softPeriod)
    return softAmplitude * envelope[bar] * CGFloat(wave)
  }

  /// Pure: one bar's soft-rail height at time `t`, in logo units.
  static func softHeight(bar: Int, lower isLower: Bool, t: TimeInterval) -> CGFloat {
    let gain = softGain(bar: bar, lower: isLower, t: t)
    return isLower ? lower[bar].h + lowerGain * gain : upper[bar].h + upperGain * gain
  }

  // MARK: Reduce Motion glow (the recording pill's voice, without movement)

  /// Each bar's glow, in logo units.
  static let glowRadius: CGFloat = 2.5
  static let glowMaxOpacity: Float = 0.85
  /// The glow follows the mean of this many recent readings, so it breathes
  /// rather than flickers.
  static let glowSmoothing = 3
}
