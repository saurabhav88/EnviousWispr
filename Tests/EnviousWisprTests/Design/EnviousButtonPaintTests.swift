import AppKit
import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// Controls review item 03 (founder 2026-12-19): the shared Settings button.
///
/// When this fails, the user sees a button label smaller than the 14 pt row text beside it, an
/// outlined action that turns into a second solid purple primary under the pointer, or a dark-mode
/// Delete whose words are unreadable while the pointer is on it.
///
/// Contrast is computed from the design book's sRGB token values, resolved in each appearance,
/// with `SunlitContrastTests`' WCAG formula; it is not a reading of rendered pixels.
@Suite(.tags(.productOutcome))
struct EnviousButtonPaintTests {
  typealias Face = EnviousButtonFace
  static let target = SunlitContrastTests.floor

  static func resolved(_ color: Color, dark: Bool) throws -> [Double] {
    try DesignTokensSyncTests.resolved(color, dark: dark)
  }

  @Test("every size's label is at the 14 pt floor; regular stays the compact height")
  func sizeMapping() {
    #expect(Face.Size.regular.fontSize == 14)
    #expect(Face.Size.medium.fontSize == 14)
    #expect(Face.Size.large.fontSize == 15)
    // The library toolbar is medium and keeps its padding; regular stays the shorter one.
    #expect(Face.Size.medium.verticalPadding == 8 && Face.Size.medium.horizontalPadding == 14)
    #expect(Face.Size.regular.verticalPadding < Face.Size.medium.verticalPadding)
    #expect(Face.Size.regular.horizontalPadding == 14)
  }

  @Test("a destructive button under the pointer uses dark page ink on coral in dark mode")
  func destructiveHoverInk() throws {
    let darkInk = Face.paint(.destructive, hovering: true, paintsEnabled: true, .dark).foreground
    let lightInk = Face.paint(.destructive, hovering: true, paintsEnabled: true, .light).foreground
    #expect(try Self.resolved(darkInk, dark: true) == Self.resolved(.stPageBg, dark: true))
    #expect(try Self.resolved(lightInk, dark: false) == [1, 1, 1, 1])

    let darkFill = Face.paint(.destructive, hovering: true, paintsEnabled: true, .dark).fill
    let lightFill = Face.paint(.destructive, hovering: true, paintsEnabled: true, .light).fill
    let dark = SunlitContrastTests.contrast(
      try Self.resolved(darkInk, dark: true), try Self.resolved(darkFill, dark: true))
    let light = SunlitContrastTests.contrast(
      try Self.resolved(lightInk, dark: false), try Self.resolved(lightFill, dark: false))
    #expect(dark >= Self.target, "dark destructive hover is \(dark):1")
    #expect(light >= Self.target, "light destructive hover is \(light):1")
  }

  @Test("an outlined button under the pointer keeps its outline and a readable label")
  func outlinedHoverStaysOutlined() throws {
    for scheme in [ColorScheme.light, .dark] {
      let dark = scheme == .dark
      let rest = Face.paint(.outlined, hovering: false, paintsEnabled: true, scheme)
      let hover = Face.paint(.outlined, hovering: true, paintsEnabled: true, scheme)
      // Same outline and wash; the hover adds a second layer of that wash, never a solid fill.
      #expect(try Self.resolved(hover.border, dark: dark) == Self.resolved(rest.border, dark: dark))
      #expect(
        try Self.resolved(hover.fill, dark: dark) == Self.resolved(.stAccentLight, dark: dark))
      #expect(
        try Self.resolved(hover.underlay, dark: dark) == Self.resolved(.stAccentLight, dark: dark))
      #expect(try Self.resolved(rest.underlay, dark: dark)[3] == 0)

      // The label on the doubled wash over the card it sits on.
      let card = try Self.resolved(dark ? .stSectionBg : .stFrostedCardBg, dark: dark)
      let ground =
        dark
        ? card : SunlitContrastTests.over(card, try Self.resolved(.stSunlitPageShade, dark: false))
      let wash = try Self.resolved(hover.fill, dark: dark)
      let behind = SunlitContrastTests.over(wash, SunlitContrastTests.over(wash, ground))
      let ratio = SunlitContrastTests.contrast(
        try Self.resolved(hover.foreground, dark: dark), behind)
      #expect(ratio >= Self.target, "\(scheme) outlined hover label is \(ratio):1")
    }
  }

  @Test("filled keeps its darker hover; disabled paint is unchanged by hover")
  func filledAndDisabled() throws {
    for scheme in [ColorScheme.light, .dark] {
      let dark = scheme == .dark
      let hover = Face.paint(.filled, hovering: true, paintsEnabled: true, scheme)
      #expect(
        try Self.resolved(hover.fill, dark: dark) == Self.resolved(.stAccentSolidHover, dark: dark))
      let off = Face.paint(.destructive, hovering: true, paintsEnabled: false, scheme)
      #expect(
        try Self.resolved(off.foreground, dark: dark) == Self.resolved(.stTextTertiary, dark: dark))
      #expect(try Self.resolved(off.fill, dark: dark)[3] == 0)
    }
  }
}
