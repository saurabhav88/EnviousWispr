import ApplicationServices
import Testing

@testable import EnviousWisprPipeline
@testable import EnviousWisprPostProcessing
@testable import EnviousWisprServices

/// #5556: when this fails, the user sees two chat sentences run together with no full stop between
/// them, or a full stop pasted into the wrong place.
@MainActor
@Suite("Chat full stop put back (#5556)", .tags(.productOutcome))
struct PendingFullStopTests {
  private static let box = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
  private static let otherBox = AXUIElementCreateApplication(1)

  /// The caret context the app would read with the caret at the end of `field`.
  private static func caret(after field: String, right: String = "", selected: Int = 0)
    -> PasteService.CaretContext
  {
    let left = String(decoding: Array(field.utf16.suffix(20)), as: UTF16.self)
    return PasteService.CaretContext(
      leftWindow: left, rightWindow: right, selectionLocation: field.utf16.count,
      selectionLength: selected, leftReachesDocumentStart: field.utf16.count <= 20)
  }

  private static func lastWord(
    pasted: String, at start: Int = 0, field: String, right: String = "", selected: Int = 0,
    in element: AXUIElement = box
  ) -> PendingFullStop.LastWord? {
    PendingFullStop(mark: ".", deliveredText: pasted, start: start, element: box)?
      .lastWord(in: caret(after: field, right: right, selected: selected), element: element)
  }

  @Test(
    "Our own ending is found right before the caret",
    arguments: [
      ("I'm running 15 minutes late ", 0, "I'm running 15 minutes late ", "late", " "),
      ("I'm running 15 minutes late ", 0, "I'm running 15 minutes late\u{A0}", "late", "\u{A0}"),
      // Slack drops the space at the end of a paste.
      ("I'm running 15 minutes late ", 0, "I'm running 15 minutes late", "late", ""),
      ("ok ", 0, "ok ", "ok", " "),
      ("ok ", 8, "Hey Sam ok ", "ok", " "),
    ])
  func found(pasted: String, start: Int, field: String, word: String, separator: String) {
    #expect(
      Self.lastWord(pasted: pasted, at: start, field: field)
        == PendingFullStop.LastWord(word: word, separator: separator))
  }

  @Test("Any other place is left alone")
  func notFound() {
    let text = "I'm running late "
    #expect(Self.lastWord(pasted: text, field: "") == nil, "the message was sent")
    #expect(Self.lastWord(pasted: text, field: "I'm running late, sorry ") == nil, "the user typed")
    #expect(Self.lastWord(pasted: text, field: "I'm running late. ") == nil, "a full stop is there")
    #expect(Self.lastWord(pasted: text, field: "I'm running late  ") == nil, "two spaces")
    #expect(Self.lastWord(pasted: "Pro ", field: "MacBookPro ") == nil, "a new draft")
    #expect(Self.lastWord(pasted: "Pro ", field: "GoPro")?.word == nil, "a new draft, one longer")
    #expect(Self.lastWord(pasted: text, field: text, right: "but") == nil, "text follows")
    #expect(Self.lastWord(pasted: text, field: text, selected: 2) == nil, "text is selected")
    #expect(Self.lastWord(pasted: text, field: text, in: Self.otherBox) == nil, "another box")
  }

  private static func join(
    _ text: String, mark: Character = ".", word: String?, separator: String = " ",
    language: String? = "en"
  ) -> (text: String, replacesLastWord: Bool)? {
    CursorInsertionRepair.fullStopJoin(
      text: text, mark: mark, lastWord: word, separator: separator, right: "",
      protectedWords: [], language: language, oracle: KernelFinalizationWiringTests.testOracle)
  }

  @Test("The new sentence keeps its capital and follows the restored mark")
  func joins() {
    #expect(Self.join("The store is closed", word: "late")?.text == "late. The store is closed ")
    #expect(Self.join("The store is closed", word: ".5")?.replacesLastWord == true)
    #expect(Self.join("घर जाओ", mark: "।", word: "है", language: "hi")?.text == "है। घर जाओ ")
    let chinese = Self.join("我马上到", mark: "。", word: nil, separator: "", language: "zh")
    #expect(chinese?.text == "。我马上到")
    #expect(chinese?.replacesLastWord == false)
  }

  @Test("No join without a word to hold on to, or across a script change")
  func declinesJoin() {
    #expect(Self.join("The store is closed", word: nil) == nil)
    #expect(Self.join("我马上到", word: "late", language: "zh") == nil)
  }
}
