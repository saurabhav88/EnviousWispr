import CoreGraphics
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// Controls item 08: the shared detailed dropdown's keyboard and height rules. **When this
/// fails, an arrow key writes a microphone or model choice the user only moved over, Escape
/// writes something, or a long list runs off the screen.** Pure model; no window is opened.
@Suite("Settings dropdown keyboard and height (controls 08)", .tags(.productOutcome))
struct SettingsDropdownKeyboardTests {
  typealias Model = SettingsDropdownKeyboardModel<String>

  /// Auto, Built-in (saved), a disabled row, USB.
  static func opened() -> Model {
    var m = Model()
    m.setEntries([
      .init(id: "auto", isEnabled: true, isChosen: false),
      .init(id: "builtin", isEnabled: true, isChosen: true),
      .init(id: "locked", isEnabled: false, isChosen: false),
      .init(id: "usb", isEnabled: true, isChosen: false),
    ])
    return m
  }

  @Test("an opening menu highlights nothing and names the saved row to scroll to")
  func opening() {
    let m = Self.opened()
    #expect(m.highlighted == nil)
    #expect(m.chosenID == "builtin")
    #expect(m.returnOutcome == .none)
  }

  @Test("arrows start on the saved choice, skip disabled rows, wrap, and never commit")
  func arrowsMoveHighlightOnly() {
    var m = Self.opened()
    m.move(1)
    #expect(m.highlighted == "builtin")
    m.move(1)
    #expect(m.highlighted == "usb", "the disabled row is skipped")
    m.move(1)
    #expect(m.highlighted == "auto", "Down wraps to the top")
    m.move(-1)
    #expect(m.highlighted == "usb", "Up wraps to the bottom")
    // Moving changed no saved choice: the entries still say Built-in.
    #expect(m.chosenID == "builtin")
  }

  @Test("Return commits the highlighted row; on the saved row it only closes")
  func returnCommits() {
    var m = Self.opened()
    m.move(1)
    #expect(m.returnOutcome == .close)
    m.move(1)
    #expect(m.returnOutcome == .commit("usb"))
  }

  @Test("Escape closes without committing, wherever the highlight is")
  func escapeCancels() {
    var m = Self.opened()
    #expect(m.escapeOutcome == .close)
    m.move(1)
    m.move(1)
    #expect(m.escapeOutcome == .close)
  }

  @Test("the pointer highlights enabled rows only and clears on leaving")
  func pointer() {
    var m = Self.opened()
    m.hover("locked")
    #expect(m.highlighted == nil)
    m.hover("auto")
    #expect(m.highlighted == "auto")
    m.move(1)
    #expect(m.highlighted == "builtin", "the keyboard continues from the pointer's row")
    m.hover(nil)
    #expect(m.highlighted == nil)
  }

  @Test("with no saved choice the first arrow lands on the first or last row")
  func noSavedChoice() {
    var down = Model()
    down.setEntries([
      .init(id: "a", isEnabled: true, isChosen: false),
      .init(id: "b", isEnabled: true, isChosen: false),
    ])
    var up = down
    down.move(1)
    up.move(-1)
    #expect(down.highlighted == "a")
    #expect(up.highlighted == "b")
  }

  @Test("a highlight on a row that disappears or turns disabled is dropped")
  func entriesChange() {
    var m = Self.opened()
    m.hover("usb")
    m.setEntries([
      .init(id: "auto", isEnabled: true, isChosen: true),
      .init(id: "usb", isEnabled: false, isChosen: false),
    ])
    #expect(m.highlighted == nil)
    #expect(m.returnOutcome == .none)
  }

  @Test("one highlight: the pointer and the keyboard replace each other, never two tints")
  func singleHighlight() {
    var m = Self.opened()
    m.move(1)
    #expect(m.highlighted == "builtin")
    m.hover("usb")
    #expect(m.highlighted == "usb", "the pointer takes the keyboard's highlight")
    m.move(-1)
    #expect(m.highlighted == "builtin", "the keyboard takes it back from the pointer's row")
  }

  @Test("an opening menu scrolls to the saved choice once, also when rows load late")
  func openingScroll() {
    var late = Model()
    #expect(late.takeOpeningScrollTarget() == nil, "no rows yet: nothing to scroll to")
    late.setEntries([.init(id: "a", isEnabled: true, isChosen: false)])
    #expect(late.takeOpeningScrollTarget() == nil, "no saved row yet")
    late.setEntries([
      .init(id: "a", isEnabled: true, isChosen: false),
      .init(id: "b", isEnabled: true, isChosen: true),
    ])
    #expect(late.takeOpeningScrollTarget() == "b")
    late.setEntries([
      .init(id: "a", isEnabled: true, isChosen: true),
      .init(id: "b", isEnabled: true, isChosen: false),
    ])
    #expect(late.takeOpeningScrollTarget() == nil, "later changes never move the list again")
  }

  @Test("focus returns to the trigger after Escape, Return or a row click, not a click-away")
  func focusReturn() {
    var f = SettingsDropdownFocusReturn()
    f.opened()
    #expect(f.takeOnClose() == false, "an outside click leaves focus where it went")

    f.opened()
    f.closedFromMenu()
    #expect(f.takeOnClose() == true, "Escape, Return or a row click hands focus back")
    #expect(f.takeOnClose() == false, "the request is used once")

    f.closedFromMenu()
    f.opened()
    #expect(f.takeOnClose() == false, "reopening clears a stale request")
  }

  @Test("the height cap follows the screen room, never more than the caller's limit")
  func heightCap() {
    let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
    // A trigger near the top: the room below it is the larger side.
    let nearTop = CGRect(x: 100, y: 800, width: 300, height: 40)
    #expect(SettingsDropdownLayout.room(trigger: nearTop, visible: visible) == 800)
    // A trigger near the bottom: the room above it.
    let nearBottom = CGRect(x: 100, y: 60, width: 300, height: 40)
    #expect(SettingsDropdownLayout.room(trigger: nearBottom, visible: visible) == 800)

    let chrome = SettingsDropdownLayout.popoverChrome
    #expect(SettingsDropdownLayout.heightCap(requested: 420, available: 800) == 420)
    #expect(SettingsDropdownLayout.heightCap(requested: 420, available: 300) == 300 - chrome)
    #expect(SettingsDropdownLayout.heightCap(requested: nil, available: 300) == 300 - chrome)
    #expect(
      SettingsDropdownLayout.heightCap(requested: 420, available: 50)
        == SettingsDropdownLayout.minimumCap)
    #expect(SettingsDropdownLayout.heightCap(requested: 420, available: nil) == 420)
    #expect(SettingsDropdownLayout.heightCap(requested: nil, available: nil) == nil)
  }

  /// When this fails, an arrow key re-highlights a row the user scrolled away from without
  /// scrolling back to it, and Return then commits a choice that is off screen.
  @Test("each arrow press is a new scroll request, even to the row highlighted before")
  func repeatedArrowTargetStillScrolls() {
    let row = UUID()
    let first = SettingsDropdownKeyboardScroll(id: row, serial: 1)
    let again = SettingsDropdownKeyboardScroll(id: row, serial: 2)
    #expect(first != again)
  }
}
