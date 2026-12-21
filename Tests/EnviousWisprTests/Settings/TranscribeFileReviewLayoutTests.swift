import AppKit
import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// #5523: the Review step stacks its cards only when two columns do not fit, decided from the
/// cards' own measured widths. Stand-in cards stand for the real ones: a rigid button card (the
/// only fixed width), a wrapping notice, a flexible path and a file name that can be long.
///
/// **What fails when this fails is a person at the 750-point window who cannot reach the
/// sidebar edge, the step bar or the processing path, or a wide window that stacks for no reason.**
@MainActor
@Suite("Transcribe a File Review layout (#5523)", .tags(.productOutcome))
struct TranscribeFileReviewLayoutTests {

  init() { _ = NSApplication.shared }

  @MainActor private final class Frames { var rects: [Int: CGRect] = [:] }

  /// Frames of the four cards in declaration order: file, path, notice, action.
  private func place(width: CGFloat, actionWidth: CGFloat, fileName: String) throws -> [CGRect] {
    let frames = Frames()
    func card<C: View>(_ index: Int, _ content: C) -> some View {
      content.background(
        GeometryReader { proxy in
          let _ = frames.rects[index] = proxy.frame(in: .named("page"))
          Color.clear
        })
    }
    let page = ReviewColumnsLayout {
      Group {
        card(0, Text(fileName).frame(maxWidth: .infinity, alignment: .leading))
        card(1, Color.clear.frame(height: 200))
        card(
          2,
          Text("A notice that wraps onto several lines when the column is narrow.")
            .frame(maxWidth: .infinity, alignment: .leading))
        // Like the real card: a flexible card around rigid buttons.
        card(
          3,
          Color.clear.frame(width: actionWidth, height: 40)
            .frame(maxWidth: .infinity, alignment: .trailing))
      }
    }
    .coordinateSpace(name: "page")
    .frame(width: width, alignment: .topLeading)
    let host = NSHostingView(rootView: page)
    host.frame = NSRect(x: 0, y: 0, width: width, height: 2_000)
    host.layoutSubtreeIfNeeded()
    return try (0..<4).map { try #require(frames.rects[$0], "card \($0) was never placed") }
  }

  @Test("two columns exactly when left minimum + gap + path fit, and for an unknown offer")
  func theBoundaryHoldsOnBothSides() {
    let fit: CGFloat = 280 + 14 + 300  // literals: independent of the layout's own constants
    #expect(ReviewColumnsLayout.isTwoColumn(width: fit, leftMinimum: 280))
    #expect(!ReviewColumnsLayout.isTwoColumn(width: fit - 0.5, leftMinimum: 280))
    #expect(!ReviewColumnsLayout.isTwoColumn(width: 0, leftMinimum: 280))
    #expect(ReviewColumnsLayout.isTwoColumn(width: nil, leftMinimum: 280))
    #expect(ReviewColumnsLayout.isTwoColumn(width: .infinity, leftMinimum: 280))
  }

  @Test("wide: the path is a 300 column on the right, the left cards stack at the rest")
  func wideKeepsTwoColumns() throws {
    let f = try place(width: 700, actionWidth: 280, fileName: "interview.wav")
    #expect(f[1].minX == 700 - 300 && f[1].minY == 0 && f[1].width == 300)
    for i in [0, 2, 3] { #expect(f[i].minX == 0 && f[i].width == 700 - 314) }
    #expect(f[0].maxY < f[2].minY && f[2].maxY < f[3].minY)
  }

  @Test("narrow: one column in reading order, nothing wider than the offer")
  func narrowStacksInReadingOrder() throws {
    let f = try place(width: 460, actionWidth: 280, fileName: "interview.wav")
    for i in 0..<4 { #expect(f[i].minX == 0 && f[i].width == 460) }
    #expect(f[0].maxY < f[1].minY && f[1].maxY < f[2].minY && f[2].maxY < f[3].minY)
  }

  @Test("a long unbroken file name wraps instead of stacking early")
  func aLongFileNameDoesNotStackEarly() throws {
    let name = String(repeating: "recording-", count: 12) + "final.wav"
    let f = try place(width: 280 + 314, actionWidth: 280, fileName: name)
    #expect(f[1].minX == 280 + 14 && f[1].minY == 0, "the long name pushed the page to one column")
  }
}
