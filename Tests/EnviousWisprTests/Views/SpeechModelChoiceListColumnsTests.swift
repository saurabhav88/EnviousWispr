import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// #5414: the speech model list's right-hand columns grow with the window. A wider window must
/// never take room from the model names, and the narrow sizes must stay as they were.
@Suite("Speech model list columns", .tags(.productOutcome))
struct SpeechModelChoiceListColumnsTests {
  typealias Layout = SpeechModelChoice.Layout

  /// The width the columns take from the row, besides the names and the icon.
  private func columnsTotal(_ width: CGFloat) -> CGFloat {
    let c = Layout.columns(forListWidth: width)
    return c.numberWidth * 2 + c.numberGap + c.buttonGap + Layout.trailingWidth
  }

  @Test("narrow lists keep the sizes they had before the columns grew")
  func narrowListsUnchanged() {
    let unmeasured = Layout.columns(forListWidth: 0)
    let compact = Layout.columns(forListWidth: Layout.compactWidth - 1)
    // Not measured yet is not compact: it used the regular 68 point columns before.
    #expect(!Layout.isCompact(listWidth: 0) && Layout.isCompact(listWidth: 1))
    #expect(unmeasured.numberWidth == 68 && unmeasured.numberGap == 12 && unmeasured.buttonGap == 12)
    #expect(compact.numberWidth == 60 && compact.numberGap == 12 && compact.buttonGap == 12)
    let atStart = Layout.columns(forListWidth: Layout.growthStartWidth)
    #expect(atStart.numberWidth == 68 && atStart.numberGap == 12 && atStart.buttonGap == 12)
  }

  @Test("a wider list gives the names at least as much room, and the growth stops at its cap")
  func namesNeverLoseRoom() {
    var previousNameRoom: CGFloat = -.infinity
    for width in stride(from: CGFloat(Layout.compactWidth), through: 2400, by: 10) {
      let room = width - columnsTotal(width)
      #expect(room >= previousNameRoom, "names lost room at \(width) pt")
      previousNameRoom = room
    }
    let capped = Layout.columns(forListWidth: 5000)
    #expect(capped.numberWidth == Layout.wideNumberWidth)
    #expect(capped.numberGap == Layout.wideNumberGap)
    #expect(capped.buttonGap == Layout.wideButtonGap)
    #expect(Layout.columns(forListWidth: Layout.growthEndWidth) == capped)
  }
}
