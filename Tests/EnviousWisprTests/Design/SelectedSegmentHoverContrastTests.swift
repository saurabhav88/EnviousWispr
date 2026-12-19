import Foundation
import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// Controls leftover: the chosen segment of a segmented picker keeps its white label readable
/// while hovered. When this fails, a hovered chosen segment's label drops under 4.5:1.
/// The white veil it replaced measured 4.20:1 (dark) and 4.79:1 (light).
@Suite("Selected segment hover contrast", .tags(.productOutcome))
struct SelectedSegmentHoverContrastTests {
  @Test("white on the hovered chosen segment is at least 4.5:1 in light and dark")
  func hoverKeepsContrast() throws {
    for dark in [false, true] {
      let fill = try DesignTokensSyncTests.resolved(SettingsHover.selectedSegmentHoverFill, dark: dark)
      let ratio = SunlitContrastTests.contrast([1, 1, 1, 1], fill)
      #expect(ratio >= 4.5, "dark=\(dark): \(ratio)")
      // The fill the picker really draws for a hovered, enabled, chosen segment.
      let drawn = try DesignTokensSyncTests.resolved(
        SegmentFill.fill(isSelected: true, hovering: true, isEnabled: true), dark: dark)
      #expect(SunlitContrastTests.contrast([1, 1, 1, 1], drawn) >= 4.5, "drawn dark=\(dark)")
    }
  }
}
