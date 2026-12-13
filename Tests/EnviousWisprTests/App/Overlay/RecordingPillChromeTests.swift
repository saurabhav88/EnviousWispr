import AppKit
import EnviousWisprCore
import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// What each recording design tells the leaf to draw (#2376 Phase 4, C2).
///
/// **The first assertion in this repo that can fail when two designs are painted
/// the same.** Before `RecordingPillChrome` the pill's appearance was a boolean
/// read eighteen times inside one view body, so "these two designs look
/// different" was not a question any test could ask — it was a property of
/// scattered ternaries. As a value it is comparable, and comparing it is what
/// this suite does.
///
/// **A Drift Guard.** When a row here fails the user sees nothing yet: it says we
/// changed our own appearance table. Whether the table reached the pixels is a
/// Live UAT row, because `fittingSize` is blind to icon, colour and corner shape.
@MainActor
@Suite(.tags(.driftGuard))
struct RecordingPillChromeTests {

  /// **Generated over the cross-product rather than hand-picked**, so a design
  /// added later is swept with no edit here. Hand-written pairs cover the cells
  /// the author thought of, which is the same blind spot the check exists to
  /// cover for.
  @Test("no two designs are painted the same")
  func chromeIsInjectiveOverDesigns() {
    let designs = RecordingPillDesign.allCases
    for a in designs {
      for b in designs where a != b {
        #expect(
          a.chrome != b.chrome,
          """
          \(a) and \(b) carry identical chrome, so one of them renders as the \
          other. That is this phase's named regression — correct model data with \
          the wrong visual treatment — and it is the one thing this value exists \
          to make observable.
          """)
      }
    }
  }

  /// The paired case that stops the sweep above passing vacuously: a design must
  /// equal ITSELF, or `Equatable` is comparing nothing and every pair differs.
  @Test("chrome is stable and self-equal", arguments: RecordingPillDesign.allCases)
  func chromeIsSelfEqual(design: RecordingPillDesign) {
    #expect(
      design.chrome == design.chrome,
      "\(design)'s chrome does not equal itself, so the injectivity sweep proves nothing")
  }

  /// **Pinned per design, read off the base revision's own branches.**
  ///
  /// `.classic` was the `false` side of every `usesPreviewLayout` read and
  /// `.readingWell` the `true` side. A wrong value here is a wrong pill, and the
  /// C1 frozen rows are what say these values reached the render — this suite
  /// says WHICH values, that one says they draw the same as before.
  @Test("the classic capsule's chrome is the boolean's false side, with the #5354 Tune-up")
  func classicChromeIsPinned() {
    let chrome = RecordingPillDesign.classic.chrome
    #expect(chrome.header == .mark)
    #expect(chrome.stackSpacing == 6)
    // #5354 Tune-up (approved Focus board): a 34 pt pill with the 26.88 pt lips box
    // centred, the visible logo 16 pt from the left end and 15 pt after the clock.
    let insets = chrome.rootInsets
    #expect(abs(insets.top - 3.56) < 0.001 && abs(insets.bottom - 3.56) < 0.001)
    #expect(abs(insets.leading - 14.32) < 0.001)
    #expect(insets.trailing == 15)
    #expect(abs(CapsulePillMetrics.lipsBox - 26.88) < 0.001)
    #expect(abs(CapsulePillMetrics.lipsToClock - 7.85) < 0.001)
    #expect(chrome.cornerStyle == .capsule)
    #expect(chrome.edge.showsRainbowLine == false, "the Tune-up Capsule has no rainbow line")
    #expect(chrome.edge == .tuneUp)
    #expect(chrome.showsListeningSentence)
    #expect(chrome.noticeInk == .capsuleWhite)
    // #4841: the notice is a bubble that takes the Capsule's full 185 pt width.
    #expect(chrome.noticeMaxWidth == nil)
    #expect(chrome.noticeInsets == EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
    #expect(chrome.wellInsets == EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
    #expect(chrome.wellInk == .capsuleWhite)
    #expect(chrome.fadesWhenWellIsFull == false)
    #expect(chrome.noticePlacement == .bubble)
  }

  @Test("the reading well's chrome is what the boolean's true side said")
  func readingWellChromeIsPinned() {
    let chrome = RecordingPillDesign.readingWell.chrome
    #expect(chrome.header == .meterStrip)
    #expect(chrome.stackSpacing == 0)
    #expect(chrome.rootInsets == EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
    #expect(chrome.cornerStyle == .rounded)
    #expect(chrome.edge.showsRainbowLine)
    #expect(chrome.edge == .standard)
    #expect(chrome.showsListeningSentence == false)
    #expect(chrome.noticeInk == .previewPalette)
    #expect(chrome.noticeMaxWidth == nil)
    #expect(chrome.noticeInsets == EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
    #expect(chrome.wellInsets == EdgeInsets(top: 12, leading: 16, bottom: 15, trailing: 16))
    #expect(chrome.wellInk == .previewPalette)
    #expect(chrome.fadesWhenWellIsFull)
    #expect(chrome.noticePlacement == .strip)
  }

  /// **The third design, which had no pin at all.** Its two siblings above fix
  /// every field; the level rail had none, so every value here could move with
  /// nothing going red. Found by a mutation of `noticeMaxWidth` that neither
  /// this suite nor `LevelRailDesignTests` noticed — and the source comment at
  /// that line already said so: "Nothing fails if it keeps the old 232 —
  /// notices would just wrap 28pt early, for ever, with no test red anywhere."
  /// A window written down rather than closed (code-design-rules.md
  /// RULE: close-the-window-never-handle-it); this closes it.
  @Test("the level rail's chrome is pinned, and its notice cap is derived rather than typed")
  func levelRailChromeIsPinned() throws {
    let chrome = RecordingPillDesign.levelRail.chrome
    #expect(chrome.header == .clockAndRail)
    #expect(chrome.stackSpacing == 6)
    #expect(chrome.rootInsets == EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14))
    #expect(chrome.cornerStyle == .capsule)
    #expect(chrome.edge.showsRainbowLine)
    #expect(chrome.edge == .standard)
    #expect(chrome.showsListeningSentence == false)
    #expect(chrome.noticeInk == .capsuleWhite)
    #expect(chrome.noticeInsets == EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
    #expect(chrome.wellInsets == EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
    #expect(chrome.wellInk == .capsuleWhite)
    #expect(chrome.fadesWhenWellIsFull == false)
    #expect(chrome.noticePlacement == .bubble)

    // #4841 §14 Q2: the bubble is capped at 210 pt, narrower than the 288 pt
    // panel, so it reads as a bubble and the locked rail keeps its width.
    #expect(chrome.noticeMaxWidth == 210)
    #expect(try #require(chrome.noticeMaxWidth) < RecordingPillDesign.levelRail.width)
  }

  /// The two inks must resolve to different colours, or the enum is a label with
  /// no consequence and every notice paints the same whatever a design asks for.
  @Test("the two inks are actually different paint")
  func inksResolveDifferently() {
    #expect(PillInk.capsuleWhite.notice != PillInk.previewPalette.notice)
    for dimmed in [true, false] {
      #expect(
        PillInk.capsuleWhite.well(dimmed: dimmed) != PillInk.previewPalette.well(dimmed: dimmed),
        "the two inks resolve to one colour at dimmed=\(dimmed)")
    }
  }

  /// And the dimmed variant must differ from the normal one within an ink, or
  /// "listening" and real words are painted identically.
  @Test("each ink dims", arguments: [PillInk.capsuleWhite, .previewPalette])
  func eachInkDims(ink: PillInk) {
    #expect(ink.well(dimmed: true) != ink.well(dimmed: false), "\(ink) does not dim")
  }

  /// **The RESOLVED values, not just the cases.** Every assertion above compares
  /// one case to another, which stays green if a case is quietly repointed at a
  /// different colour or duration — the enum would still be injective and the
  /// chrome table would still read correctly while the pill changed. These pin
  /// what the cases actually produce, at the shipped values.

  @Test("the shipped ink values are what they have always been")
  func resolvedValuesAreShipped() {
    #expect(PillInk.capsuleWhite.notice == Color.white.opacity(0.95))
    #expect(PillInk.capsuleWhite.well(dimmed: false) == .white.opacity(0.92))
    #expect(PillInk.capsuleWhite.well(dimmed: true) == .white.opacity(0.5))
    #expect(PillInk.previewPalette.notice == PreviewPillPalette.notice)
    #expect(PillInk.previewPalette.well(dimmed: false) == PreviewPillPalette.text)
    #expect(PillInk.previewPalette.well(dimmed: true) == PreviewPillPalette.textDimmed)
  }
}
