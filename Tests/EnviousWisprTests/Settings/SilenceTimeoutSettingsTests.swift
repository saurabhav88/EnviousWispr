import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #3765 PR-C: the pause-duration slider's offered values, which the dev control door now
/// checks against too.
///
/// When this fails, the user sees a pause-duration slider with a different range or step.
@Suite(.tags(.productOutcome))
struct SilenceTimeoutSettingsTests {
  @Test("the slider offers 0.5 to 5.0 seconds in quarter-second steps")
  func sliderRangeAndStep() {
    #expect(SilenceTimeoutSlider.range == 0.5...5.0)
    #expect(SilenceTimeoutSlider.step == 0.25)
  }

  @Test("the values the slider can land on are exactly the nineteen quarter-second stops")
  func offeredValues() {
    let stops = stride(from: 0.5, through: 5.0, by: 0.25).map { $0 }
    #expect(stops.count == 19)
    #expect(stops.allSatisfy(SilenceTimeoutSlider.offers))
    for value in [0.25, 0.49, 0.6, 1.1, 2.9, 3.01, 4.99, 5.01, 5.25, -1, .infinity, .nan] {
      #expect(SilenceTimeoutSlider.offers(value) == false, "\(value)")
    }
  }

  /// Independent expectations typed from the packet's readout (Foundation, up to two decimals,
  /// trailing zeros trimmed), not produced by the formatter under test.
  static let english = [
    "0.5", "0.75", "1", "1.25", "1.5", "1.75", "2", "2.25", "2.5", "2.75", "3", "3.25", "3.5",
    "3.75", "4", "4.25", "4.5", "4.75", "5",
  ]

  @Test("all nineteen positions show their exact value in English and German")
  func everyPositionShowsItsExactValue() {
    let stops = stride(from: 0.5, through: 5.0, by: 0.25).map { $0 }
    #expect(stops.count == 19 && Self.english.count == 19)
    let us = Locale(identifier: "en_US")
    let de = Locale(identifier: "de_DE")
    for (value, text) in zip(stops, Self.english) {
      #expect(SilenceTimeoutSlider.valueText(value, locale: us) == "\(text)s", "\(value) en_US")
      #expect(
        SilenceTimeoutSlider.valueText(value, locale: de)
          == "\(text.replacingOccurrences(of: ".", with: ","))s", "\(value) de_DE")
    }
    // The two positions the old one-decimal label rounded away.
    #expect(SilenceTimeoutSlider.valueText(1.25, locale: us) == "1.25s")
    #expect(SilenceTimeoutSlider.valueText(1.75, locale: de) == "1,75s")
  }

  @Test("the spoken value carries the exact number and a spelled-out unit")
  func spokenValue() {
    let us = SilenceTimeoutSlider.spokenValue(1.25, locale: Locale(identifier: "en_US"))
    #expect(us.contains("1.25") && us.localizedCaseInsensitiveContains("second"), "\(us)")
    let de = SilenceTimeoutSlider.spokenValue(1.75, locale: Locale(identifier: "de_DE"))
    #expect(de.contains("1,75") && de.localizedCaseInsensitiveContains("sekunde"), "\(de)")
  }

  @Test("the slider is wired with the exact badge text, a name and a spoken value")
  func screenWiring() throws {
    let source = try String(
      contentsOf: RepoRoot.url.appending(
        path: "Sources/EnviousWisprAppKit/Views/Settings/SpeechEngineSettingsView.swift"),
      encoding: .utf8)
    #expect(source.contains("valueText: { SilenceTimeoutSlider.valueText($0) }"))
    #expect(source.contains("spokenValue: { SilenceTimeoutSlider.spokenValue($0) }"))
    let components = try String(
      contentsOf: RepoRoot.url.appending(
        path: "Sources/EnviousWisprAppKit/Views/Settings/SettingsComponents.swift"),
      encoding: .utf8)
    #expect(components.contains(".accessibilityLabel(Text(label))"))
  }
}
