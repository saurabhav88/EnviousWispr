import Foundation

/// The pause-duration ("stop on silence") slider's offered values: the one owner the
/// Speech Engine screen's slider and the dev control door's checked write both read
/// (#3765 PR-C). The range, the step and the two end labels live here (#4671); the screen
/// reads all four, so none can drift from the others.
enum SilenceTimeoutSlider {
  static let range: ClosedRange<Double> = 0.5...5.0
  static let step: Double = 0.25

  /// The slider's end labels, formatted from the range with the screen's one-decimal style.
  /// (The value badge shows up to two decimals; see `valueText`.)
  static var lowLabel: String { label(range.lowerBound) }
  static var highLabel: String { label(range.upperBound) }

  private static func label(_ seconds: Double) -> String {
    String(format: "%.1fs", locale: .current, seconds)
  }

  /// The value badge's text: the number in `locale` with up to two decimals and no trailing
  /// zeros (0.5, 0.75, 1, 1.25 s), then the "s" unit the screen always showed. A quarter-second
  /// step needs two decimals; one decimal showed 1.25 as 1.2 and 1.75 as 1.8 (#controls-06).
  static func valueText(_ seconds: Double, locale: Locale = .current) -> String {
    "\(number(seconds, locale: locale))s"
  }

  /// What VoiceOver reads as the slider's value: the exact number and the unit spelled out.
  static func spokenValue(_ seconds: Double, locale: Locale = .current) -> String {
    let unit = Measurement(value: seconds, unit: UnitDuration.seconds)
    return unit.formatted(
      .measurement(
        width: .wide, usage: .asProvided,
        numberFormatStyle: .number.precision(.fractionLength(0...2)).locale(locale)
      ).locale(locale))
  }

  private static func number(_ seconds: Double, locale: Locale) -> String {
    seconds.formatted(.number.precision(.fractionLength(0...2)).locale(locale))
  }

  /// Whether `seconds` is a value the slider can land on: inside the range and on a step
  /// from its lower end. Off-step values are refused, never rounded.
  static func offers(_ seconds: Double) -> Bool {
    guard range.contains(seconds) else { return false }
    let steps = (seconds - range.lowerBound) / step
    return steps == steps.rounded()
  }
}
