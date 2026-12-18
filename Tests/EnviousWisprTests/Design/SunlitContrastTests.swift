import AppKit
import Foundation
import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// Sunlit light mode (#5452) puts text on a lavender and peach picture and on frosted cards, which
/// are darker than the near-white grounds the text colors were chosen for. When this fails, the user
/// sees light-mode text too faint to read on a Sunlit page or card.
///
/// It measures each light text color against every ground Sunlit draws behind text: the page
/// picture's two ends (its shade and its sunlight), the frosted card over each end, each card's own
/// solid fill drawn for the plain look (Reduce transparency, Increase contrast, Setup), a selected choice (`SunlitSelectedFill`: the
/// Setup and Settings accent washes over the frosted or solid card), and, for transcript text, the
/// frosted card
/// under the 8% playback and 18% selected-turn accent tints (`MeetingAfterTurnList`). The picture's
/// pixels lie between its two ends, so the two ends bound every point in between.
@Suite(.tags(.productOutcome))
struct SunlitContrastTests {
  typealias RGBA = [Double]

  static let floor = 4.5

  /// Every color the app draws as light-mode TEXT on Sunlit pages and cards.
  static let textColors: [(name: String, color: Color)] = [
    ("stTextPrimary", .stTextPrimary), ("stTextSecondary", .stTextSecondary),
    ("stTextTertiary", .stTextTertiary), ("stTextBody", .stTextBody),
    ("stAccent", .stAccent), ("stSuccess", .stSuccess), ("stWarning", .stWarning),
    ("stError", .stError),
    ("obTextPrimary", .obTextPrimary), ("obTextSecondary", .obTextSecondary),
    ("obTextTertiary", .obTextTertiary), ("obSuccessText", .obSuccessText),
    ("obAccent", .obAccent),
    ("firstRunTextTertiary", .firstRunTextTertiary),
    ("firstRunSuccessText", .firstRunSuccessText), ("firstRunErrorText", .firstRunErrorText),
  ]

  /// The colors transcript turns draw their text in: the speaker name (light draws it in
  /// `stTextPrimary`, `TurnDocumentView`), the playable time (`stAccent`), the plain time and the
  /// words.
  static let transcriptTextColors: [(name: String, color: Color)] = [
    ("stTextPrimary", .stTextPrimary), ("stAccent", .stAccent),
    ("stTextTertiary", .stTextTertiary), ("stTextSecondary", .stTextSecondary),
    ("stTextBody", .stTextBody),
  ]

  static func light(_ color: Color) throws -> RGBA {
    try DesignTokensSyncTests.resolved(color, dark: false)
  }

  /// `top` painted over an opaque `bottom`.
  static func over(_ top: RGBA, _ bottom: RGBA) -> RGBA {
    let a = top[3]
    return (0..<3).map { top[$0] * a + bottom[$0] * (1 - a) } + [1]
  }

  static func luminance(_ c: RGBA) -> Double {
    func linear(_ v: Double) -> Double {
      v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linear(c[0]) + 0.7152 * linear(c[1]) + 0.0722 * linear(c[2])
  }

  static func contrast(_ a: RGBA, _ b: RGBA) -> Double {
    let (x, y) = (luminance(a), luminance(b))
    return (max(x, y) + 0.05) / (min(x, y) + 0.05)
  }

  /// The grounds behind ordinary text, by name.
  static func grounds() throws -> [(String, RGBA)] {
    let shade = try light(.stSunlitPageShade)
    let sun = try light(.stSunlitPageSun)
    let frost = try light(.stFrostedCardBg)
    let plain = try light(.stSunlitCardPlain)
    var result: [(String, RGBA)] = [
      ("page shade", shade), ("page sunlight", sun),
      ("frosted card on shade", over(frost, shade)), ("frosted card on sunlight", over(frost, sun)),
      ("solid selected-choice ground", plain),
    ]
    // The plain look draws each card's own solid fill (`SunlitCardStyle`): every base in use.
    for (baseName, base) in [
      ("stSectionBg", Color.stSectionBg), ("stInputBg", .stInputBg), ("obSurface", .obSurface),
      ("obCardBg", .obCardBg),
    ] {
      result.append(("\(baseName) solid card", try light(base)))
    }
    for (tintName, tint) in [
      ("firstRunAccentSoft", try light(.firstRunAccentSoft)), ("stAccentLight", try light(.stAccentLight)),
    ] {
      result.append(("\(tintName) selected card on shade", over(tint, over(frost, shade))))
      result.append(("\(tintName) selected card on sunlight", over(tint, over(frost, sun))))
      result.append(("\(tintName) selected solid card", over(tint, plain)))
    }
    return result
  }

  /// The grounds behind transcript text: the frosted card, plain and under each accent tint.
  static func transcriptGrounds() throws -> [(String, RGBA)] {
    let accent = try light(.stAccent)
    let frost = try light(.stFrostedCardBg)
    var result: [(String, RGBA)] = []
    for (endName, end) in [
      ("shade", try light(.stSunlitPageShade)), ("sunlight", try light(.stSunlitPageSun)),
    ] {
      let card = over(frost, end)
      result.append(("card on \(endName)", card))
      for tint in [0.08, 0.18] {
        let tinted = over(Array(accent[0..<3]) + [tint], card)
        result.append(("\(Int(tint * 100))% tint on \(endName)", tinted))
      }
    }
    return result
  }

  @Test("every light text color reads at 4.5:1 on every Sunlit ground")
  func textReadsOnEverySunlitGround() throws {
    let grounds = try Self.grounds()
    for (name, color) in Self.textColors {
      let text = try Self.light(color)
      for (groundName, ground) in grounds {
        let ratio = Self.contrast(Self.over(text, ground), ground)
        #expect(
          ratio >= Self.floor,
          "\(name) is \(String(format: "%.2f", ratio)):1 on the \(groundName), under 4.5:1")
      }
    }
  }

  @Test("transcript names and times read at 4.5:1 on plain, playing and selected turns")
  func transcriptTextReadsUnderTheTurnTints() throws {
    let grounds = try Self.transcriptGrounds()
    #expect(grounds.count == 6)
    for (name, color) in Self.transcriptTextColors {
      let text = try Self.light(color)
      for (groundName, ground) in grounds {
        let ratio = Self.contrast(Self.over(text, ground), ground)
        #expect(
          ratio >= Self.floor,
          "\(name) is \(String(format: "%.2f", ratio)):1 on the \(groundName), under 4.5:1")
      }
    }
  }

  @Test("the solid card for Reduce transparency is the frosted card over the page shade, opaque")
  func solidCardIsTheFrostMadeOpaque() throws {
    let solid = try Self.light(.stSunlitCardPlain)
    let expected = Self.over(try Self.light(.stFrostedCardBg), try Self.light(.stSunlitPageShade))
    #expect(solid[3] == 1)
    for i in 0..<3 { #expect(abs(solid[i] - expected[i]) < 0.003, "channel \(i)") }
  }
}

/// The plain look (Reduce transparency, Increase contrast, the quiet Setup window) once painted
/// every card one solid color, so a box inside a card vanished: the "About 2x" box on the speech
/// screen and the hold and double-press tiles on the key screen. When this fails, the user sees a
/// card's inner boxes melt into it.
@Suite(.tags(.productOutcome))
@MainActor
struct SunlitPlainCardTests {
  static func quietLight() -> EnvironmentValues {
    var environment = EnvironmentValues()
    environment.colorScheme = .light
    environment.sunlitQuiet = true
    return environment
  }

  @Test("a box inside a card keeps a different color from the card under the plain look")
  func nestedCardsStayApart() {
    let environment = Self.quietLight()
    let outer = SunlitCardStyle(base: .obSurface).resolve(in: environment)
    let inner = SunlitCardStyle(base: .obCardBg).resolve(in: environment)
    #expect(outer == Color.obSurface.resolve(in: environment))
    #expect(inner == Color.obCardBg.resolve(in: environment))
    #expect(outer != inner)
  }

  @Test("a selected choice keeps the solid card ground its contrast was measured on")
  func selectedChoiceGroundIsTheSolidCard() {
    let environment = Self.quietLight()
    let ground = SunlitCardStyle(base: .clear, plain: .stSunlitCardPlain).resolve(in: environment)
    #expect(ground == Color.stSunlitCardPlain.resolve(in: environment))
  }
}

/// The Sunlit pictures are painted from DESIGN.md colors by `scripts/design/generate-sunlit-art.py`,
/// which records the colors it used in `sunlit-art.json`. Internal drift guard: it fails when a
/// Sunlit wall color changes in DESIGN.md and the pictures were not painted again.
@Suite(.tags(.driftGuard))
struct SunlitArtSyncTests {
  struct Art: Decodable {
    let layers: [String: [String: String]]
  }

  static func hex(_ rgba: [Double]) -> String {
    String(
      format: "#%02x%02x%02x", Int((rgba[0] * 255).rounded()), Int((rgba[1] * 255).rounded()),
      Int((rgba[2] * 255).rounded()))
  }

  @Test("both Sunlit pictures load from the app bundle")
  @MainActor
  func picturesAreBundled() {
    #expect(SunlitArt.image(.canvas) != nil, "sunlit-canvas.jpg is missing from the app bundle")
    #expect(SunlitArt.image(.page) != nil, "sunlit-page.jpg is missing from the app bundle")
  }

  @Test("the bundled Sunlit pictures were painted with today's Sunlit colors")
  func picturesMatchTheBook() throws {
    let url = RepoRoot.url.appending(
      path: "Sources/EnviousWisprAppKit/Resources/sunlit-art.json")
    let art = try JSONDecoder().decode(Art.self, from: Data(contentsOf: url))
    let tokens: [String: Color] = [
      "Color.stSunlitCanvasShade": .stSunlitCanvasShade,
      "Color.stSunlitCanvasSun": .stSunlitCanvasSun,
      "Color.stSunlitPageShade": .stSunlitPageShade, "Color.stSunlitPageSun": .stSunlitPageSun,
    ]
    var checked = 0
    for (picture, colors) in art.layers {
      for (token, recorded) in colors {
        let color = try #require(tokens[token], "\(picture) names an unknown color \(token)")
        let current = Self.hex(try DesignTokensSyncTests.resolved(color, dark: false))
        #expect(
          current == recorded,
          """
          \(picture) was painted with \(token) \(recorded), but DESIGN.md now says \(current). \
          Run scripts/design/generate-sunlit-art.py.
          """)
        checked += 1
      }
    }
    #expect(checked == tokens.count)
  }
}
